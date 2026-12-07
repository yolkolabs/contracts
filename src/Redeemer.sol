// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {RedeemerWallet} from "./RedeemerWallet.sol";
import {StockConverter} from "./StockConverter.sol";
import {IStockRegistry} from "./interfaces/IStockSwap.sol";
import {StockGroups} from "./lib/StockGroups.sol";

interface IYolkoDrop721 {
    function redeemer() external view returns (address);
    function minter() external view returns (address);
    function payeeInitCodeHash() external view returns (bytes32);
    function ownerOf(uint256 tokenId) external view returns (address);
    function transferFrom(address from, address to, uint256 tokenId) external;
    function burn(uint256 tokenId) external;
}

/// @notice D69 stock-backed 721: the ledger of every YolkoDrop. Every NFT holds
/// real stock (B20), bought at mint by YolkoMinter and paid out as stock at redeem.
///
/// Custody (R-1): the stock sits in the creator's RedeemerWallet (CREATE2, salt =
/// creator), never here, so a B20 issuer block on one custody address affects one
/// creator. Per-NFT payees (salt = (drop, tokenId), D25) receive royalty in ETH, WETH
/// or USDC (AUD-01). This contract holds only R3 owed in ETH/USDC and holder claims
/// whose push failed (ETH/USDC); stock claims stay in the custody wallet.
///
/// D99 multi-stock: a drop holds 1..16 stocks (`stocksOf`, fixed at create); token `id`
/// holds `stocks[(id - 1) % k]` (StockGroups, shared with YolkoMinter). Every stock
/// ledger row is per (drop, stock).
///
/// Mint (YolkoMinter only, D70): per stock group j of the mint, `priceUsdc * n_j` USDC
/// was swapped into stock that landed in the custody wallet; `creditMint` books what
/// arrived. Each token keeps its own group's share (`mintStockOf[drop][tokenId]`): pool
/// prices move, so two NFTs of one drop may hold different amounts. Split per token on
/// per = stockIn_j / n_j, in stock units: the NFT keeps per * backingBps, the creator the
/// rest plus stockIn_j % n_j (P32: no mint R3, D93). D94: a free drop books nothing.
/// P12/P13 fallback: a group whose swap failed (pool, slippage) arrives as USDC instead;
/// each token's backing share goes to its payee as `pendingUsdc` (converted later by
/// `harvestAndConvert`, paid as USDC at redeem), the creator's share to `accruedUsdc`.
///
/// Royalty (D35, AUD-01): `harvest` splits fresh ETH/USDC on a payee. The creator's
/// share and R3 leave the payee as before; the NFT's share stays there as pending
/// ETH/USDC. `harvestAndConvert` then turns the pending backing into the token's stock
/// along a caller-chosen route (D24 pool check, D16 feed bounds, AUD-04 sequencer; the
/// swaps run in `converter`, P24), atomically and with fixed gas (F36); any failure
/// leaves it pending for the next attempt.
///
/// Redeem: burn, then the NFT's stock goes wallet -> holder. A failed transfer (B20
/// block or pause) becomes `claimableStock[drop][stock][holder]`, withdrawable only to the
/// same address (R-2: no redirect around a blocklist). Pending ETH/USDC is paid as is.
/// No swap at redeem. Stranded here (D27): the backing goes to the creator. D91: only
/// this contract can burn, and only a token it holds, so a token never burns outside
/// a close (the F31/R-8 holder burn is gone, and with it `releaseBurned`).
///
/// `booked[creator][stock]` is the ledger's total in a wallet; every credit asserts
/// the wallet's balance covers it (Pre-Mortem 3).
///
/// Airdrop (D98): `airdropAdmin` (feeSink at deploy, set only by feeSink, 0 = off) may add
/// a token's own stock to open tokens' backing (`topUpStockOf`, one stock per call, P16),
/// pulled from itself into the creator's wallet. Closed and stranded tokens are skipped. It only ever adds: there
/// is no path back out except the token's own close.
/// @custom:website https://yolko.xyz
contract Redeemer is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;
    uint16 public constant R3_CAP_BPS = 1000; // royalty R3 (D78); P32: no mint R3
    /// F36: fixed gas for the conversion leg, so its outcome does not depend on the tx
    /// gas limit. Measured two-hop leg on an anvil Base fork with real B20 (old redeem
    /// leg, same swaps): p50 ~751k, max 838,121.
    uint256 public constant CONVERT_GAS = 1_600_000;
    uint256 internal constant CONVERT_RESERVE = 100_000;

    struct SwapConfig {
        address registry;
        address weth;
        address usdc;
        address ethUsdFeed;
        address clFactory1;
        address clFactory2;
        address sequencerFeed; // Chainlink L2 sequencer uptime feed (D39)
        uint16 ethMaxSlippageBps;
    }

    /// Caller-chosen pools (D24). `minStockOut` is the caller's own floor on top of the feed's.
    struct Route {
        address ethUsdcPool;
        address stockPool;
        uint256 minStockOut;
    }

    struct Collection {
        address creator;
        uint16 backingBps;
        uint16 royaltyBackingBps;
        uint16 r3Bps; // royalty R3
        uint128 priceUsdc; // D70: USDC (6 decimals) per token, fixed at create (D21); 0 = free (D79)
        uint64 minted; // YolkoMinter credits, == drop.totalMinted
        uint64 closed; // redeemed + stranded/burned released
    }

    address public immutable controller;
    address public immutable minter;
    address public immutable feeSink;
    /// D33: every wallet/payee is a proxy of this one implementation (deployed here).
    address public immutable walletImpl;
    bytes32 public immutable walletInitCodeHash;
    address public immutable registry;
    address public immutable weth;
    address public immutable usdc;
    /// P24: swap and feed code, built here; only this contract may call it.
    address public immutable converter;

    mapping(address drop => Collection) internal _c;
    /// D99: the drop's stocks (1..16, allowlisted at create); token id holds stocks[(id-1) % k].
    mapping(address drop => address[]) internal _stocks;
    mapping(address creator => address[]) internal _drops;
    mapping(address drop => mapping(uint256 tokenId => bool)) public redeemed;

    // ---- stock ledger (all of it sits in the creator's custody wallet)
    mapping(address creator => mapping(address stock => uint256)) public booked;
    mapping(address drop => mapping(uint256 tokenId => uint256)) public royaltyStock;
    /// D70: the NFT's share of its own mint (0 once closed or never minted).
    mapping(address drop => mapping(uint256 tokenId => uint256)) public mintStockOf;
    /// Σ mintStockOf over the drop's live tokens of `stock`.
    mapping(address drop => mapping(address stock => uint256)) public mintBackingOutstanding;
    mapping(address drop => mapping(address stock => uint256)) public creatorStock;
    mapping(address drop => mapping(address stock => mapping(address holder => uint256))) public claimableStock;
    /// D98: stock the airdrop admin added to a live token (0 once closed).
    mapping(address drop => mapping(uint256 tokenId => uint256)) public topUpStockOf;
    /// D98: the only caller of `topUp`/`topUpRange`; feeSink sets it, 0 turns airdrops off.
    address public airdropAdmin;

    // ---- royalty backing (and P13 mint fallback) not yet converted (sits on the NFT's payee)
    mapping(address drop => mapping(uint256 tokenId => uint256)) public pendingEth;
    mapping(address drop => mapping(uint256 tokenId => uint256)) public pendingUsdc;
    /// FR-1: who a closed token's `pendingUsdc` is owed to when it could not leave the payee.
    mapping(address drop => mapping(uint256 tokenId => address)) public stuckUsdcTo;
    /// CR-17: USDC that reached a payee while its NFT was live but could not be split at
    /// close (payee blacklisted). The next harvest splits it at the live rates.
    mapping(address drop => mapping(uint256 tokenId => uint256)) public unsplitLiveUsdc;

    // ---- ETH ledger: creator royalty share in the wallet, R3 and failed pushes here
    mapping(address drop => uint256) public accrued; // D37
    mapping(address creator => uint256) public accruedTotal;
    mapping(address holder => uint256) public claimable;
    uint256 public feeOwed;

    // ---- USDC ledger (AUD-01): creator share, R3 and failed pushes here
    mapping(address drop => uint256) public accruedUsdc;
    mapping(address holder => uint256) public claimableUsdc;
    uint256 public feeOwedUsdc;

    /// The one wallet whose release() this contract is currently receiving.
    address transient _incoming;

    event Registered(address indexed drop, address indexed creator, address[] stocks, uint256 priceUsdc, uint16 backingBps, uint16 royaltyBackingBps, uint16 r3Bps);
    /// P17: one per stock group of a mint; `each` is every token's backing, the creator got the rest.
    event MintCredited(address indexed drop, address indexed stock, uint256 stockIndex, uint256 n, uint256 stockIn, uint256 each, uint256 toCreator);
    /// P12/P13: the group's swap failed; `usdc` arrived instead, `backingEach` went to each token's payee.
    event MintBackingDeferred(address indexed drop, address indexed stock, uint256 stockIndex, uint256 n, uint256 usdc, uint256 backingEach);
    event Harvested(address indexed drop, uint256 indexed tokenId, uint256 backingAdded, uint256 toCreator, uint256 fee);
    event HarvestedUsdc(address indexed drop, uint256 indexed tokenId, uint256 backingAdded, uint256 toCreator, uint256 fee);
    event HarvestConverted(address indexed drop, uint256 indexed tokenId, uint256 ethIn, uint256 usdcIn, uint256 stockOut);
    event ConvertFailed(address indexed drop, uint256 indexed tokenId, bytes reason);
    event RedeemedStock(address indexed drop, uint256 indexed tokenId, address indexed holder, address stock, uint256 amount, bool pushed);
    event RedeemedPending(address indexed drop, uint256 indexed tokenId, address indexed holder, uint256 eth, bool ethPushed, uint256 usdc, bool usdcPushed);
    event StrandedBurned(address indexed drop, uint256 indexed tokenId, uint256 stockToCreator, uint256 ethToCreator, uint256 usdcToCreator); // D27
    event StockWithdrawn(address indexed drop, address indexed stock, address indexed holder, uint256 amount);
    event CreatorClaimed(address indexed creator, uint256 amount);
    event DropClaimed(address indexed drop, address indexed creator, uint256 eth, uint256 usdc);
    event StockClaimed(address indexed drop, address indexed stock, uint256 amount);
    event StockClaimDeferred(address indexed drop, address indexed stock, uint256 amount);
    event UnattributedSwept(address indexed creator, uint256 amount);
    event CreatorClaimDeferred(address indexed creator, uint256 amount); // AUD-03
    event ClaimWithdrawn(address indexed holder, address to, uint256 amount);
    event FeeFlushed(uint256 amount);
    event FeeFlushedUsdc(uint256 amount);
    event UsdcClaimed(address indexed creator, uint256 amount, bool pushed);
    event UsdcClaimWithdrawn(address indexed holder, address to, uint256 amount);
    event UsdcStuck(address indexed drop, uint256 indexed tokenId, address indexed to, uint256 amount); // FR-1
    event StuckUsdcReleased(address indexed drop, uint256 indexed tokenId, address indexed to, uint256 amount, bool pushed);
    event AirdropAdminSet(address indexed previous, address indexed next); // D98
    event ToppedUp(address indexed drop, uint256 indexed tokenId, uint256 amount);
    /// reason 1 = redeemed, 2 = stranded here (D27, not yet burned).
    event TopUpSkipped(address indexed drop, uint256 indexed tokenId, uint8 reason);
    event TopUpBatch(address indexed drop, address indexed stock, address indexed admin, uint256 total, uint256 count, uint256 skipped);

    error NotController(address caller);
    error NotMinter(address caller);
    error BadRate();
    error BadPrice();
    error AlreadyRegistered();
    error ZeroCreator();
    /// D91: the drop is not wired to this Redeemer, its YolkoMinter and its payee init hash.
    error DropMiswired(address drop);
    error NotRegistered(address collection);
    error AlreadyRedeemed(address collection, uint256 tokenId);
    error NotOwner(address caller);
    error NotStranded(address collection, uint256 tokenId);
    error UnexpectedEth(address sender);
    error EthSendFailed();
    error StockNotAllowed(address stock);
    error NotSelf();
    error InsufficientGasForConvert(uint256 have, uint256 need); // F36
    error NothingConverted(); // P24: nothing reached the wallet, whatever the converter returned
    error WalletDeployFailed();
    error NotMinted(address collection, uint256 tokenId); // CR-6
    error NotStuck(address collection, uint256 tokenId);
    error StillStuck(address collection, uint256 tokenId);
    error NotCreatorsDrop(address drop);
    error Unbacked(address creator, address stock, uint256 balance, uint256 booked);
    error NotFeeSink(address caller); // D98
    error NotAirdropAdmin(address caller);
    error BadTopUp();
    error NothingToTopUp();

    constructor(address controller_, address minter_, address feeSink_, SwapConfig memory s) {
        controller = controller_;
        minter = minter_;
        feeSink = feeSink_;
        airdropAdmin = feeSink_; // D98 K1: no new constructor parameter
        emit AirdropAdminSet(address(0), feeSink_);
        address impl = address(new RedeemerWallet());
        walletImpl = impl;
        walletInitCodeHash = keccak256(_proxyInitCode(impl));
        registry = s.registry;
        weth = s.weth;
        usdc = s.usdc;
        // P24: slippage bounds and the sequencer feed are checked by its constructor.
        converter = address(
            new StockConverter(
                s.registry, s.weth, s.usdc, s.ethUsdFeed, s.clFactory1, s.clFactory2, s.sequencerFeed, s.ethMaxSlippageBps
            )
        );
    }

    // ------------------------------------------------------------------ admin

    /// @notice Called by DropController in the createDrop transaction. Rates and price are
    /// final. D70: the R-10 rounding check moved to `creditMint` (the stock per token is
    /// known only there); any USDC price registers, 0 = free (D79; the 1 $ floor is UI policy).
    /// D99: `stocks` (1..16, no repeats, k <= supply) are bounded by DropController; each
    /// must be allowlisted now (fail-closed).
    function register(
        address drop,
        address creator,
        uint128 priceUsdc,
        uint16 backingBps,
        uint16 royaltyBackingBps,
        uint16 r3Bps,
        address[] calldata stocks
    ) external {
        if (msg.sender != controller) revert NotController(msg.sender);
        if (backingBps > BPS || royaltyBackingBps > BPS || r3Bps > R3_CAP_BPS) revert BadRate();
        if (creator == address(0)) revert ZeroCreator();
        for (uint256 j; j < stocks.length; j++) {
            (bool allowed,,,,) = IStockRegistry(registry).allowedStocks(stocks[j]);
            if (!allowed) revert StockNotAllowed(stocks[j]); // fail-closed
        }
        if (_c[drop].creator != address(0)) revert AlreadyRegistered();
        // D91: the drop must burn only via this contract, mint only via our YolkoMinter and
        // pay royalty to the payees this contract deploys (Pre-Mortem 1: a wrong init hash
        // sends royalty to an address nobody can deploy). Parity: Deploy721Stack.verifyDrop.
        if (
            IYolkoDrop721(drop).redeemer() != address(this) || IYolkoDrop721(drop).minter() != minter
                || IYolkoDrop721(drop).payeeInitCodeHash() != walletInitCodeHash
        ) revert DropMiswired(drop);
        _c[drop] = Collection(creator, backingBps, royaltyBackingBps, r3Bps, priceUsdc, 0, 0);
        _stocks[drop] = stocks;
        _drops[creator].push(drop);
        emit Registered(drop, creator, stocks, priceUsdc, backingBps, royaltyBackingBps, r3Bps);
    }

    /// @notice YolkoMinter only, after the mint's stock reached the creator's wallet and
    /// before YolkoDrop.mint, so the new tokens are minted + 1 .. minted + qty (I2).
    /// `stockIn[j]` is what group j's swap brought (stock index order, P8; read only for a
    /// touched group not in `fallbackMask`). A group in `fallbackMask` swapped nothing:
    /// its `priceUsdc * n_j` USDC is pulled from YolkoMinter (P13). Group sizes come from
    /// StockGroups, the code YolkoMinter sized its swaps with (P25). A free drop (D94)
    /// books nothing. R-10: a credited group's per = stockIn / n must be positive (P27:
    /// YolkoMinter only credits got >= n).
    function creditMint(address drop, uint256 qty, uint256[] calldata stockIn, uint256 fallbackMask) external {
        if (msg.sender != minter) revert NotMinter(msg.sender);
        Collection storage c = _registered(drop);
        uint256 first = uint256(c.minted) + 1;
        c.minted += SafeCast.toUint64(qty);
        if (c.priceUsdc == 0) return;
        _wallet(c.creator); // custody must have code before any transfer out of it
        address[] storage st = _stocks[drop];
        uint256 k = st.length;
        for (uint256 j; j < k; j++) {
            uint256 n = StockGroups.count(first, qty, k, j);
            if (n == 0) continue;
            uint256 id0 = StockGroups.firstOf(first, k, j);
            if (fallbackMask & (1 << j) != 0) _defer(drop, c, st[j], j, n, id0, k);
            else _credit(drop, c, st[j], j, n, id0, k, stockIn[j]);
        }
    }

    /// @dev One swapped group: per token `each` = per * backingBps (P32), the creator the
    /// rest of `got` (rounding included).
    function _credit(
        address drop,
        Collection storage c,
        address stock,
        uint256 j,
        uint256 n,
        uint256 id0,
        uint256 k,
        uint256 got
    ) internal {
        uint256 per = got / n;
        if (per == 0) revert BadPrice();
        uint256 each = per * c.backingBps / BPS;
        if (each != 0) {
            for (uint256 i; i < n; i++) {
                mintStockOf[drop][id0 + i * k] = each;
            }
            mintBackingOutstanding[drop][stock] += each * n;
        }
        uint256 toCreator = got - each * n;
        creatorStock[drop][stock] += toCreator;
        _book(c.creator, stock, int256(got));
        emit MintCredited(drop, stock, j, n, got, each, toCreator);
    }

    /// @dev P13: one group that fell back to USDC. Each token's backing share waits on its
    /// payee as `pendingUsdc` (the payee may have no code yet: Internal 8, `_close` and
    /// `convertLeg` deploy it first); the creator's share joins `accruedUsdc`.
    function _defer(address drop, Collection storage c, address stock, uint256 j, uint256 n, uint256 id0, uint256 k)
        internal
    {
        uint256 total = uint256(c.priceUsdc) * n;
        IERC20(usdc).safeTransferFrom(minter, address(this), total);
        uint256 each = uint256(c.priceUsdc) * c.backingBps / BPS;
        if (each != 0) {
            for (uint256 i; i < n; i++) {
                uint256 id = id0 + i * k;
                pendingUsdc[drop][id] = each;
                IERC20(usdc).safeTransfer(payeeOf(drop, id), each);
            }
        }
        accruedUsdc[drop] += total - each * n;
        emit MintBackingDeferred(drop, stock, j, n, total, each);
    }

    /// @notice D98 K1/K11: feeSink (the Treasury Safe) names the airdrop admin; 0 turns airdrops off.
    function setAirdropAdmin(address next) external {
        if (msg.sender != feeSink) revert NotFeeSink(msg.sender);
        emit AirdropAdminSet(airdropAdmin, next);
        airdropAdmin = next;
    }

    /// @notice D98: adds `amounts[i]` of `stock` to token `ids[i]`'s backing (a repeated id
    /// sums), pulled from the admin into the creator's wallet. P16: every id must hold
    /// `stock`, else BadTopUp. Closed and stranded tokens are skipped (K4: a last-moment
    /// redeem must not sink the batch).
    function topUp(address drop, address stock, uint256[] calldata ids, uint256[] calldata amounts)
        external
        nonReentrant
    {
        Collection storage c = _topUpStart(drop);
        uint256 n = ids.length;
        if (n == 0 || n != amounts.length) revert BadTopUp();
        uint256 total;
        uint256 count;
        for (uint256 i; i < n; i++) {
            if (amounts[i] == 0) revert BadTopUp();
            _minted(c, drop, ids[i]);
            if (_tokenStock(drop, ids[i]) != stock) revert BadTopUp();
            if (_topUpOne(drop, ids[i], amounts[i])) {
                total += amounts[i];
                count++;
            }
        }
        _topUpFinish(c, drop, stock, total, count, n - count);
    }

    /// @notice D98: `perToken` to every open token of `stock` in `fromId..toId` (a whole
    /// collection: 1..minted). P16: walks only that stock's ids (step k); `skipped` counts
    /// the ids actually visited, not a formula.
    function topUpRange(address drop, address stock, uint256 fromId, uint256 toId, uint256 perToken)
        external
        nonReentrant
    {
        Collection storage c = _topUpStart(drop);
        if (fromId == 0 || fromId > toId || perToken == 0) revert BadTopUp();
        _minted(c, drop, toId);
        address[] storage st = _stocks[drop];
        uint256 k = st.length;
        uint256 j;
        while (st[j] != stock) {
            if (++j == k) revert BadTopUp();
        }
        uint256 seen;
        uint256 count;
        for (uint256 id = StockGroups.firstOf(fromId, k, j); id <= toId; id += k) {
            seen++;
            if (_topUpOne(drop, id, perToken)) count++;
        }
        _topUpFinish(c, drop, stock, perToken * count, count, seen - count);
    }

    /// @dev Only ETH this contract asked one of its wallets for (MR-7: no leg unwraps WETH
    /// here since P24; the swaps run in the converter).
    receive() external payable {
        if (msg.sender != _incoming) revert UnexpectedEth(msg.sender);
    }

    // ------------------------------------------------------------------ permissionless upkeep

    /// @notice Splits royalty that reached the NFT's payee since the last harvest.
    function harvest(address drop, uint256 tokenId) external nonReentrant {
        Collection storage c = _registered(drop);
        _minted(c, drop, tokenId);
        _harvest(drop, tokenId, c);
    }

    /// @notice Harvest, then try to turn the NFT's pending ETH/USDC backing into stock
    /// along `r`. Never reverts on a failed conversion: the backing stays pending
    /// (`ConvertFailed`). Reverts only below the fixed leg gas (F36), so a starved call
    /// cannot pass for a failed route.
    function harvestAndConvert(address drop, uint256 tokenId, Route calldata r)
        external
        nonReentrant
        returns (uint256 stockOut)
    {
        Collection storage c = _registered(drop);
        _minted(c, drop, tokenId);
        _harvest(drop, tokenId, c);
        if (redeemed[drop][tokenId]) return 0;
        if (pendingEth[drop][tokenId] == 0 && pendingUsdc[drop][tokenId] == 0) return 0;
        uint256 need = CONVERT_GAS * 64 / 63 + CONVERT_RESERVE;
        if (gasleft() < need) revert InsufficientGasForConvert(gasleft(), need);
        try this.convertLeg{gas: CONVERT_GAS}(drop, tokenId, r) returns (uint256 out) {
            stockOut = out;
        } catch (bytes memory reason) {
            emit ConvertFailed(drop, tokenId, reason);
        }
    }

    /// @dev Atomic conversion, callable only by this contract from `harvestAndConvert`:
    /// a revert anywhere (pool, feed, sequencer, slippage, cap, B20 policy) undoes it all
    /// and the backing stays pending on the payee.
    function convertLeg(address drop, uint256 tokenId, Route calldata r) external returns (uint256 stockOut) {
        if (msg.sender != address(this)) revert NotSelf();
        address creator = _c[drop].creator;
        address stock = _tokenStock(drop, tokenId);
        uint256 ethIn = pendingEth[drop][tokenId];
        uint256 usdcIn = pendingUsdc[drop][tokenId];
        address p = payeeOf(drop, tokenId);
        if (ethIn != 0) _pull(p, ethIn);
        if (usdcIn != 0) {
            _payee(p, drop, tokenId); // Internal 8: a mint fallback (P13) may sit on a payee with no code
            RedeemerWallet(payable(p)).transferToken(usdc, converter, usdcIn);
        }
        // P24: the swaps (and every feed, sequencer, cap and pool check) run in the
        // converter; the stock that reached the wallet is measured here.
        address w = _wallet(creator);
        uint256 b0 = IERC20(stock).balanceOf(w);
        StockConverter(converter).convert{value: ethIn}(stock, usdcIn, w, r.ethUsdcPool, r.stockPool, r.minStockOut);
        stockOut = IERC20(stock).balanceOf(w) - b0;
        if (stockOut == 0) revert NothingConverted(); // the backing stays pending
        pendingEth[drop][tokenId] = 0;
        pendingUsdc[drop][tokenId] = 0;
        royaltyStock[drop][tokenId] += stockOut;
        _book(creator, stock, int256(stockOut));
        emit HarvestConverted(drop, tokenId, ethIn, usdcIn, stockOut);
    }

    /// @notice D37 Clanker-style claim: anyone may trigger, funds always go to `creator`.
    /// Pays the selected drops' ETH and USDC royalty share and their stock share (sale
    /// share, post-burn backing), stock by stock. A stock transfer the B20 rejects stays
    /// booked (`StockClaimDeferred`, that stock only); a rejected ETH push becomes
    /// `claimable` (AUD-03).
    function claim(address creator, address[] calldata drops) external nonReentrant returns (uint256 amount) {
        uint256 amountUsdc;
        for (uint256 i; i < drops.length; i++) {
            address d = drops[i];
            if (_c[d].creator != creator || creator == address(0)) revert NotCreatorsDrop(d);
            uint256 a = accrued[d];
            uint256 u = accruedUsdc[d];
            if (a != 0) accrued[d] = 0;
            if (u != 0) accruedUsdc[d] = 0;
            address[] storage st = _stocks[d];
            for (uint256 j; j < st.length; j++) {
                address stock = st[j];
                uint256 s = creatorStock[d][stock];
                if (s == 0) continue;
                if (_sendStock(creator, stock, creator, s)) {
                    creatorStock[d][stock] = 0;
                    emit StockClaimed(d, stock, s);
                } else {
                    emit StockClaimDeferred(d, stock, s);
                }
            }
            amount += a;
            amountUsdc += u;
            if (a != 0 || u != 0) emit DropClaimed(d, creator, a, u);
        }
        accruedTotal[creator] -= amount;
        _payCreator(creator, amount);
        if (amountUsdc != 0) emit UsdcClaimed(creator, amountUsdc, _pushUsdc(creator, amountUsdc));
    }

    /// @notice Pays wallet ETH booked nowhere (a donation). Stock is never swept here.
    function sweepUnattributed(address creator) external nonReentrant returns (uint256 amount) {
        amount = walletOf(creator).balance - accruedTotal[creator];
        emit UnattributedSwept(creator, amount);
        _payCreator(creator, amount);
    }

    /// @notice Sends R3 owed in ETH and USDC to feeSink (USDC stays owed if its transfer fails).
    function flushFee() external nonReentrant returns (uint256 amount) {
        uint256 u = feeOwedUsdc;
        if (u != 0 && _trySendUsdc(feeSink, u)) {
            feeOwedUsdc = 0;
            emit FeeFlushedUsdc(u);
        }
        amount = feeOwed;
        if (amount == 0) return 0;
        feeOwed = 0;
        _send(feeSink, amount);
        emit FeeFlushed(amount);
    }

    // ------------------------------------------------------------------ redeem

    /// @notice Redeem by safeTransferFrom(holder, this, id). The previous owner is paid.
    function onERC721Received(address, address from, uint256 tokenId, bytes calldata)
        external
        nonReentrant
        returns (bytes4)
    {
        Collection storage c = _registered(msg.sender);
        if (redeemed[msg.sender][tokenId]) revert AlreadyRedeemed(msg.sender, tokenId);
        IYolkoDrop721(msg.sender).burn(tokenId);
        _close(msg.sender, tokenId, c, from);
        return this.onERC721Received.selector;
    }

    /// @notice Redeem by approval (for wallets that cannot safeTransferFrom). Owner only.
    /// Returns the stock paid (or deferred to `claimableStock`).
    function redeem(address drop, uint256 tokenId) external nonReentrant returns (uint256 amount) {
        Collection storage c = _registered(drop);
        address owner = IYolkoDrop721(drop).ownerOf(tokenId);
        if (msg.sender != owner) revert NotOwner(msg.sender);
        IYolkoDrop721(drop).transferFrom(owner, address(this), tokenId); // no callback
        IYolkoDrop721(drop).burn(tokenId);
        amount = _close(drop, tokenId, c, owner);
    }

    /// @notice D27: an NFT sent here without the callback (plain transferFrom) is
    /// burned and its whole backing goes to the creator. Anyone may call.
    function burnStranded(address drop, uint256 tokenId) external nonReentrant {
        Collection storage c = _registered(drop);
        bool ours;
        try IYolkoDrop721(drop).ownerOf(tokenId) returns (address o) {
            ours = o == address(this);
        } catch {}
        if (!ours) revert NotStranded(drop, tokenId);
        IYolkoDrop721(drop).burn(tokenId);
        _close(drop, tokenId, c, address(0));
    }

    /// @notice FR-1: a closed token's USDC backing that could not leave its payee (USDC
    /// blacklist) goes to whom it was owed at close, once the payee can send again.
    /// Anyone may call; the USDC only ever goes to `stuckUsdcTo` (a failed push defers
    /// to its `claimableUsdc`).
    function releaseStuckUsdc(address drop, uint256 tokenId) external nonReentrant returns (uint256 amount) {
        address to = stuckUsdcTo[drop][tokenId];
        if (to == address(0)) revert NotStuck(drop, tokenId);
        address p = payeeOf(drop, tokenId);
        _harvestUsdc(drop, tokenId, _c[drop], p, false); // CR-17: live split of the unsplit part
        if (unsplitLiveUsdc[drop][tokenId] != 0) revert StillStuck(drop, tokenId);
        amount = pendingUsdc[drop][tokenId];
        if (!_releaseUsdc(p, amount)) revert StillStuck(drop, tokenId);
        pendingUsdc[drop][tokenId] = 0;
        stuckUsdcTo[drop][tokenId] = address(0);
        bool pushed = _pushUsdc(to, amount);
        emit StuckUsdcReleased(drop, tokenId, to, amount, pushed);
    }

    /// @notice R-2: a holder whose stock transfer failed withdraws it, to itself only.
    function withdrawStock(address drop, address stock) external nonReentrant returns (uint256 amount) {
        Collection storage c = _registered(drop);
        amount = claimableStock[drop][stock][msg.sender];
        if (amount == 0) return 0;
        claimableStock[drop][stock][msg.sender] = 0;
        _book(c.creator, stock, -int256(amount));
        RedeemerWallet(payable(walletOf(c.creator))).transferToken(stock, msg.sender, amount);
        emit StockWithdrawn(drop, stock, msg.sender, amount);
    }

    /// @notice A holder or creator whose ETH push failed withdraws to any address.
    function withdrawClaimable(address payable to) external nonReentrant returns (uint256 amount) {
        amount = claimable[msg.sender];
        if (amount == 0) return 0;
        claimable[msg.sender] = 0;
        _send(to, amount);
        emit ClaimWithdrawn(msg.sender, to, amount);
    }

    /// @notice AUD-01: a holder or creator whose USDC push failed withdraws to any address.
    function withdrawClaimableUsdc(address to) external nonReentrant returns (uint256 amount) {
        amount = claimableUsdc[msg.sender];
        if (amount == 0) return 0;
        claimableUsdc[msg.sender] = 0;
        IERC20(usdc).safeTransfer(to, amount);
        emit UsdcClaimWithdrawn(msg.sender, to, amount);
    }

    // ------------------------------------------------------------------ views

    function walletOf(address creator) public view returns (address) {
        return _predict(keccak256(abi.encode(creator)));
    }

    function payeeOf(address drop, uint256 tokenId) public view returns (address) {
        return _predict(keccak256(abi.encode(drop, tokenId)));
    }

    function creatorOf(address drop) external view returns (address) {
        return _c[drop].creator;
    }

    /// @notice D99: the drop's stocks in stock index order; token id holds stocks[(id-1) % k].
    function stocksOf(address drop) external view returns (address[] memory) {
        return _stocks[drop];
    }

    function collectionOf(address drop) external view returns (Collection memory) {
        return _c[drop];
    }

    function dropsOf(address creator) external view returns (address[] memory) {
        return _drops[creator];
    }

    /// @notice Stock a holder gets for `tokenId` now: its own mint share, converted royalty
    /// and airdropped stock (D98). Pending ETH/USDC royalty backing (not yet converted) is
    /// `pendingEth` / `pendingUsdc` (P18: a mint fallback too); unharvested royalty is not
    /// counted. `stock` is the token's stock (0 for an unminted id); `amount` 0 once closed.
    function backingOf(address drop, uint256 tokenId) external view returns (address stock, uint256 amount) {
        Collection storage c = _c[drop];
        if (c.creator == address(0) || tokenId == 0 || tokenId > c.minted) return (address(0), 0);
        stock = _tokenStock(drop, tokenId);
        if (!redeemed[drop][tokenId]) {
            amount = mintStockOf[drop][tokenId] + royaltyStock[drop][tokenId] + topUpStockOf[drop][tokenId];
        }
    }

    // ------------------------------------------------------------------ internals

    function _registered(address drop) internal view returns (Collection storage c) {
        c = _c[drop];
        if (c.creator == address(0)) revert NotRegistered(drop);
    }

    /// @dev D99: the stock token `id` holds (StockGroups, shared with YolkoMinter).
    function _tokenStock(address drop, uint256 id) internal view returns (address) {
        address[] storage st = _stocks[drop];
        return st[StockGroups.indexOf(id, st.length)];
    }

    /// @dev D35: R3 on the whole royalty; the backing's slice is carved first, the
    /// creator's is the remainder (post-burn, `live` false, the creator's share is all of it).
    /// The one split both royalty assets use (ETH and USDC, D36): parity by construction.
    function _royaltySplit(uint256 fresh, Collection storage c, bool live)
        internal
        view
        returns (uint256 backingAdd, uint256 toCreator, uint256 fee)
    {
        fee = fresh * c.r3Bps / BPS;
        toCreator = fresh - fee;
        if (live) {
            uint256 g = fresh * c.royaltyBackingBps / BPS;
            backingAdd = g - g * c.r3Bps / BPS;
            toCreator = fresh - g - (fee - (g - backingAdd));
        }
    }

    /// @dev Moves the stock ledger total of the creator's wallet; a credit must be covered.
    function _book(address creator, address stock, int256 delta) internal {
        mapping(address => uint256) storage b = booked[creator];
        if (delta < 0) {
            b[stock] -= uint256(-delta);
            return;
        }
        uint256 total = b[stock] + uint256(delta);
        b[stock] = total;
        uint256 bal = IERC20(stock).balanceOf(walletOf(creator));
        if (bal < total) revert Unbacked(creator, stock, bal, total);
    }

    function _accrue(address drop, address creator, uint256 amount) internal {
        accrued[drop] += amount;
        accruedTotal[creator] += amount;
    }

    /// CR-6: upkeep only for minted ids, so no event names a token the indexer has never seen.
    function _minted(Collection storage c, address drop, uint256 tokenId) internal view {
        if (tokenId == 0 || tokenId > c.minted) revert NotMinted(drop, tokenId);
    }

    function _harvest(address drop, uint256 tokenId, Collection storage c) internal {
        address p = payeeOf(drop, tokenId);
        bool live = !redeemed[drop][tokenId];
        // AUD-01: WETH (an accepted offer's fee item) becomes ETH on the payee, then splits as ETH.
        if (IERC20(weth).balanceOf(p) != 0) {
            _payee(p, drop, tokenId);
            RedeemerWallet(payable(p)).unwrap(weth);
        }
        _harvestUsdc(drop, tokenId, c, p, live);
        uint256 kept = pendingEth[drop][tokenId];
        uint256 fresh = p.balance - kept;
        if (fresh == 0) return;
        _payee(p, drop, tokenId);
        (uint256 backingAdd, uint256 toCreator, uint256 fee) = _royaltySplit(fresh, c, live);
        if (backingAdd != 0) pendingEth[drop][tokenId] = kept + backingAdd;
        _pull(p, toCreator + fee);
        feeOwed += fee;
        if (toCreator != 0) {
            _send(_wallet(c.creator), toCreator);
            _accrue(drop, c.creator, toCreator);
        }
        emit Harvested(drop, tokenId, backingAdd, toCreator, fee);
    }

    /// @dev AUD-01: the ETH split on the payee's USDC. State is written only if the
    /// creator and R3 slices actually left the payee (a blacklisted payee is skipped).
    function _harvestUsdc(address drop, uint256 tokenId, Collection storage c, address p, bool live) internal {
        uint256 kept = pendingUsdc[drop][tokenId];
        uint256 fresh = IERC20(usdc).balanceOf(p) - kept;
        if (fresh == 0) return;
        _payee(p, drop, tokenId);
        // CR-17: the part that arrived while live but could not be split at close keeps
        // the live split; its backing slice joins the stuck amount owed at close.
        uint256 liveFresh = unsplitLiveUsdc[drop][tokenId];
        if (live || liveFresh > fresh) liveFresh = 0; // payee balances only grow; defensive
        (uint256 backingAdd, uint256 toCreator, uint256 fee) = _royaltySplit(fresh - liveFresh, c, live);
        if (liveFresh != 0) {
            (uint256 b2, uint256 t2, uint256 f2) = _royaltySplit(liveFresh, c, true);
            backingAdd += b2;
            toCreator += t2;
            fee += f2;
        }
        if (toCreator + fee != 0 && !_releaseUsdc(p, toCreator + fee)) return;
        if (liveFresh != 0) unsplitLiveUsdc[drop][tokenId] = 0;
        if (backingAdd != 0) pendingUsdc[drop][tokenId] = kept + backingAdd;
        accruedUsdc[drop] += toCreator;
        feeOwedUsdc += fee;
        emit HarvestedUsdc(drop, tokenId, backingAdd, toCreator, fee);
    }

    /// @dev `tokenId` was just burned by the caller (redeem or burnStranded). Pays its
    /// backing to `holder`, or to the creator when `holder == 0` (D27).
    function _close(address drop, uint256 tokenId, Collection storage c, address holder)
        internal
        returns (uint256 stockAmount)
    {
        _harvest(drop, tokenId, c); // royalty that arrived before the burn: live split
        redeemed[drop][tokenId] = true;
        c.closed += 1;
        address stock = _tokenStock(drop, tokenId);
        uint256 mintShare = mintStockOf[drop][tokenId];
        stockAmount = mintShare + royaltyStock[drop][tokenId] + topUpStockOf[drop][tokenId]; // D98
        if (mintShare != 0) {
            mintStockOf[drop][tokenId] = 0;
            mintBackingOutstanding[drop][stock] -= mintShare;
        }
        royaltyStock[drop][tokenId] = 0;
        topUpStockOf[drop][tokenId] = 0;
        uint256 ethNet = pendingEth[drop][tokenId];
        pendingEth[drop][tokenId] = 0;
        address p = payeeOf(drop, tokenId);
        // AUD-01: the USDC backing moves here first; one that cannot leave the payee stays booked there.
        uint256 usdcNet = pendingUsdc[drop][tokenId];
        // Internal 8: a mint fallback (P13) may sit on a payee no harvest ever deployed.
        if (usdcNet != 0) _payee(p, drop, tokenId);
        // CR-17: live royalty `_harvest` could not split (payee blacklisted) stays on the payee.
        uint256 unsplit = IERC20(usdc).balanceOf(p) - usdcNet;
        if (unsplit != 0) unsplitLiveUsdc[drop][tokenId] = unsplit;
        bool released = usdcNet != 0 && _releaseUsdc(p, usdcNet);
        if (released) pendingUsdc[drop][tokenId] = 0;
        // FR-15: the unsplit part is owed even when the kept backing did leave the payee.
        if ((usdcNet != 0 && !released) || unsplit != 0) {
            address owed = holder == address(0) ? c.creator : holder; // FR-1
            stuckUsdcTo[drop][tokenId] = owed;
            emit UsdcStuck(drop, tokenId, owed, released ? 0 : usdcNet);
            if (!released) usdcNet = 0;
        }
        if (ethNet != 0) _pull(p, ethNet);

        if (holder == address(0)) {
            creatorStock[drop][stock] += stockAmount; // stays in the wallet, still booked
            accruedUsdc[drop] += usdcNet;
            if (ethNet != 0) {
                _send(_wallet(c.creator), ethNet);
                _accrue(drop, c.creator, ethNet);
            }
            emit StrandedBurned(drop, tokenId, stockAmount, ethNet, usdcNet);
            return 0;
        }

        bool pushed = stockAmount != 0 && _sendStock(c.creator, stock, holder, stockAmount);
        if (!pushed && stockAmount != 0) claimableStock[drop][stock][holder] += stockAmount;
        emit RedeemedStock(drop, tokenId, holder, stock, stockAmount, pushed);
        if (ethNet != 0 || usdcNet != 0) {
            bool usdcPushed = usdcNet != 0 && _pushUsdc(holder, usdcNet);
            bool ethPushed;
            if (ethNet != 0) {
                (ethPushed,) = holder.call{value: ethNet}("");
                if (!ethPushed) claimable[holder] += ethNet;
            }
            emit RedeemedPending(drop, tokenId, holder, ethNet, ethPushed, usdcNet, usdcPushed);
        }
    }

    function _topUpStart(address drop) internal view returns (Collection storage c) {
        if (msg.sender != airdropAdmin) revert NotAirdropAdmin(msg.sender); // 0 = off: no caller is 0
        c = _registered(drop);
    }

    /// @dev K4: a redeemed token, or one sitting here unburned (stranded, D27), is skipped.
    function _topUpOne(address drop, uint256 id, uint256 amount) internal returns (bool) {
        uint8 reason = redeemed[drop][id] ? 1 : IYolkoDrop721(drop).ownerOf(id) == address(this) ? 2 : 0;
        if (reason != 0) {
            emit TopUpSkipped(drop, id, reason);
            return false;
        }
        topUpStockOf[drop][id] += amount;
        emit ToppedUp(drop, id, amount);
        return true;
    }

    /// @dev Pulls exactly `total` into the creator's wallet; a short arrival (fee-on-transfer,
    /// a B20 no-op) reverts, so the rows never exceed what arrived.
    function _topUpFinish(Collection storage c, address drop, address stock, uint256 total, uint256 count, uint256 skipped)
        internal
    {
        if (total == 0) revert NothingToTopUp();
        address w = _wallet(c.creator);
        uint256 b0 = IERC20(stock).balanceOf(w);
        IERC20(stock).safeTransferFrom(msg.sender, w, total);
        uint256 got = IERC20(stock).balanceOf(w) - b0;
        if (got != total) revert Unbacked(c.creator, stock, got, total);
        _book(c.creator, stock, int256(total));
        emit TopUpBatch(drop, stock, msg.sender, total, count, skipped);
    }

    /// @dev Stock wallet -> `to`; false (ledger untouched) when the B20 rejects it.
    function _sendStock(address creator, address stock, address to, uint256 amount) internal returns (bool ok) {
        try RedeemerWallet(payable(walletOf(creator))).transferToken(stock, to, amount) {
            _book(creator, stock, -int256(amount));
            ok = true;
        } catch {}
    }

    function _payee(address p, address drop, uint256 tokenId) internal {
        if (p.code.length == 0) _deploy(keccak256(abi.encode(drop, tokenId)));
    }

    function _releaseUsdc(address p, uint256 amount) internal returns (bool) {
        try RedeemerWallet(payable(p)).transferToken(usdc, address(this), amount) {
            return true;
        } catch {
            return false;
        }
    }

    /// @dev USDC transfer that reports failure (blacklist) instead of reverting.
    function _trySendUsdc(address to, uint256 amount) internal returns (bool) {
        (bool ok, bytes memory ret) = usdc.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return ok && ret.length >= 32 && abi.decode(ret, (bool));
    }

    /// @dev Push or defer to `claimableUsdc` (never reverts); returns whether it was pushed.
    function _pushUsdc(address to, uint256 amount) internal returns (bool ok) {
        ok = _trySendUsdc(to, amount);
        if (!ok) claimableUsdc[to] += amount;
    }

    function _wallet(address creator) internal returns (address w) {
        w = walletOf(creator);
        if (w.code.length == 0) _deploy(keccak256(abi.encode(creator)));
    }

    function _deploy(bytes32 salt) internal {
        bytes memory code = _proxyInitCode(walletImpl);
        address a;
        assembly ("memory-safe") {
            a := create2(0, add(code, 0x20), mload(code), salt)
        }
        if (a == address(0)) revert WalletDeployFailed();
    }

    /// @dev D33, 0xSplits-style minimal proxy (51-byte runtime):
    ///   36 6005 57 00 5b            CALLDATASIZE; if 0 -> STOP (ETH accepted, 15 gas: S8 stipend)
    ///   <EIP-1167 body, impl>       else delegatecall impl, bubble result/revert
    /// The 1167 body's internal JUMPDEST moves from 0x2b to 0x31 (6-byte prefix).
    /// Init: 3d 6033 80 600a 3d 39 81 f3 = copy 0x33 bytes from offset 0x0a, return them.
    function _proxyInitCode(address impl) internal pure returns (bytes memory) {
        return abi.encodePacked(
            hex"3d603380600a3d3981f3",
            hex"36600557005b363d3d373d3d3d363d73",
            impl,
            hex"5af43d82803e903d91603157fd5bf3"
        );
    }

    function _pull(address wallet, uint256 amount) internal {
        _incoming = wallet;
        RedeemerWallet(payable(wallet)).release(amount);
        _incoming = address(0);
    }

    /// @dev AUD-03: pull from the creator wallet and push; a rejected push becomes `claimable`.
    function _payCreator(address creator, uint256 amount) internal {
        if (amount == 0) return;
        _pull(_wallet(creator), amount);
        (bool ok,) = creator.call{value: amount}("");
        if (ok) {
            emit CreatorClaimed(creator, amount);
        } else {
            claimable[creator] += amount;
            emit CreatorClaimDeferred(creator, amount);
        }
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthSendFailed();
    }

    function _predict(bytes32 salt) internal view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, walletInitCodeHash)))));
    }
}
