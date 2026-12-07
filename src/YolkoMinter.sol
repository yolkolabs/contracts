// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ICLPool, IWETH, CLMath} from "./interfaces/IStockSwap.sol";
import {CLPools} from "./lib/CLPools.sol";
import {StockGroups} from "./lib/StockGroups.sol";

interface IRedeemerMint {
    function creditMint(address drop, uint256 qty, uint256[] calldata stockIn, uint256 fallbackMask) external;
    function stocksOf(address drop) external view returns (address[] memory);
    function converter() external view returns (address);
}

interface IStockFloor {
    /// @notice P35/P40: StockConverter's feed floor for `usdcIn` USDC of `stock`.
    function stockFloor(address stock, uint256 usdcIn) external view returns (uint256);
}

interface IYolkoDropMint {
    /// @notice D91: mints ids totalMinted + 1 .. totalMinted + qty to `to`; returns the first.
    function mint(address to, uint256 qty) external returns (uint256 firstTokenId);
}

interface IProtocolRewardsDeposit {
    function deposit(address to, bytes4 why, string calldata comment) external payable;
}

/// @notice D69/D70: the only minter of every Yolko 721 drop (D91: an immutable of the
/// YolkoDrop impl; the drop has no sale of its own). The price is fixed in USDC (D70);
/// every mint turns exactly `priceUsdc * qty` USDC into the drop's stocks in the same
/// transaction (D70-a), the pools paying the creator's custody wallet, then books what
/// arrived (Redeemer.creditMint: per-token backing) and mints (YolkoDrop.mint). Ownerless,
/// no pause, not upgradeable (R-6).
///
/// P35 (F1b, MM-1; D70-b's "reads no feed" ends here): the payer picks the pools and the
/// floors, and Slipstream pools are permissionless, so a leg is also held to the
/// protocol's feed floor (StockConverter.stockFloor, P40: registry maxSlippageBps on a
/// fresh feed, 500 bps on the last answer otherwise, P38/P39). A leg under it, or a floor
/// that cannot be read, falls back to USDC: the price always arrives in full.
///
/// D99 multi-stock: a drop holds k stocks (Redeemer.stocksOf, the one source, P5); token
/// id holds stocks[(id - 1) % k]. A mint of qty tokens touches group j n_j times
/// (StockGroups, the code the Redeemer books with, P25) and buys it with one exact-input
/// swap of `priceUsdc * n_j` USDC.
///
/// One funding step (P14), then the groups:
///  - USDC: transferFrom(msg.sender -> here, priceUsdc * qty);
///  - ETH (R-14): one exact-output WETH -> USDC swap of priceUsdc * qty on a canonical
///    WETH/USDC pool, paid here; its callback wraps exactly the WETH owed out of the ETH
///    budget (msg.value - fee, else OverMaxIn). The unused budget is refunded to msg.sender.
/// Each touched group then swaps from this contract's USDC (`try pool.swap{gas: LEG_GAS}`,
/// P31). The callback checks the stock that reached the wallet against
/// max(minStockOutPerToken[j] * n_j, n_j, feed floor) (P27, P35) and the exact USDC owed. A group whose
/// swap reverts falls back (P12): its USDC goes to the Redeemer, which parks each token's
/// backing as pendingUsdc on its payee (P13). A non-canonical pool, too little gas for a
/// leg, or a leg that burns its whole LEG_GAS reverts the mint instead (P26). At the end
/// this contract holds exactly the USDC it held before (P15: a delta, so a donation cannot
/// block mints). A free drop (D79, priceUsdc 0) swaps nothing (D94): no pool or array read,
/// the token starts with 0 backing.
/// The payer is always msg.sender (R-5): no function takes a `from`, and permit is
/// only ever consumed for msg.sender (try/catch, R-7: a front-run permit does not
/// break the mint, the allowance it set is used).
///
/// Fee (R-3, D92): 0.000777 ETH per token, all of it to the Treasury through
/// ProtocolRewards, paid and free drops alike: no referral, creator or backing share.
/// The USDC path takes exactly the fee in ETH; the ETH path takes the fee plus the budget.
/// D101: a creator on `feeWaiverOf` (set by `feeWaiverAdmin`, whom only the Treasury
/// names; 0 freezes the list) may create a drop with no fee; the waiver is read at
/// configure and fixed in the Sale, so delisting never changes an existing drop.
///
/// Gate (waitlist GTM plan 2026-11-21, K7/K8): a drop's creator may, once and before
/// the sale starts, set an EIP-712 mint pass gate. While it is open (start <= now <
/// until) the plain entries revert Gated(); the *Pass entries need a
/// MintPass(drop, to, deadline) signed by gate.signer. One counter (mintedTo) holds both
/// limits: <= gate.maxPerAddress inside the window, <= sale.maxPerAddress always. The
/// creator can only narrow the window (closeGate); the signer never changes.
///
/// Holder gate (plan 2026-12-05, K15-K17): a creator may, in the createDrop transaction only,
/// fix two optional slots that never change afterwards. Access: `balanceOf(to) >= threshold`
/// on an ERC20 or ERC721 (K16: the balance at mint time, so it can be borrowed or moved
/// between wallets; `maxPerAddress` softens that), else NotHolder. Bonus: an ERC721 whose
/// holder may claim `extra` more mints per tokenId, once per (drop, tokenId) however the
/// token moves afterwards (K1). Both tokens are creator-chosen and untrusted: every read is
/// a gas-capped staticcall and any failure reads as "not a holder".
/// @custom:website https://yolko.xyz
contract YolkoMinter is ReentrancyGuardTransient, EIP712 {
    using SafeERC20 for IERC20;

    uint256 public constant MINT_FEE = 0.000777 ether; // D92: all of it to the Treasury
    /// F36/P26: fixed gas for one group's swap, so its outcome does not depend on the tx gas
    /// limit. Provisional until the F2 fork measurement (largest leg × margin).
    uint256 public constant LEG_GAS = 2_000_000; // P36: F2 fork, largest 75k $ leg 1.10M (8 pools x 2 blocks)
    /// MM-2: a leg that ran out of gas in a nested frame leaves ~LEG_GAS/64 unspent per
    /// level (63/64 rule); one that spent at least this much counts as out of gas (P26).
    uint256 internal constant LEG_OOG = LEG_GAS - LEG_GAS / 32;
    /// P40: fixed gas for the feed floor read, so a feed that eats gas makes the group fall
    /// back instead of making the outcome depend on the tx gas limit.
    uint256 public constant FLOOR_GAS = 150_000;
    uint256 internal constant LEG_RESERVE = 60_000;

    // 0 was the stock payment (D69), removed by D70-b; the values stay for the indexer.
    uint8 internal constant PAY_USDC = 1;
    uint8 internal constant PAY_ETH = 2;

    struct Sale {
        uint128 priceUsdc; // D70: USDC (6 decimals) per token; 0 = free (D79)
        uint64 start;
        uint64 end; // L0 window semantics: start <= now < end; 0 = not configured
        uint32 maxPerAddress; // per recipient, 0 = unlimited
        address creator;
        bool feeWaived; // D101: no MINT_FEE on this drop; only a creator on feeWaiverOf at configure
        address wallet; // creator's custody (Redeemer.walletOf(creator))
    }

    /// P8: per stock, in the drop's stock index order (Redeemer.stocksOf), length exactly k
    /// on a priced drop (not read on a free one). Entries of groups the mint does not touch
    /// are not read (P28).
    struct Legs {
        address[] pools; // canonical USDC/stock CL pool per stock
        uint256[] minStockOutPerToken; // the caller's floor per token of that stock
    }

    /// `stockIn[j]`: stock group j brought (0 when untouched or fallen back); bit j of
    /// `fallbackMask`: group j waits as USDC (P12). `paid`: USDC, or wei of the ETH budget.
    struct Minted {
        uint256 firstTokenId;
        uint256 fallbackMask;
        uint256 paid;
        uint256[] stockIn;
    }

    struct Gate {
        address signer; // 0 = no gate
        uint64 until; // exclusive; the gate is open while now < until
        uint32 maxPerAddress; // per recipient inside the window, <= Sale.maxPerAddress
    }

    /// Holder gate rules (K15). Slot 0 packs accessToken, accessKind and bonusExtra, so a drop
    /// without rules costs one SLOAD in `_open`.
    struct Rules {
        address accessToken; // 0 = no access slot
        uint8 accessKind; // 1 = ERC20, 2 = ERC721 (the check is balanceOf for both)
        uint32 bonusExtra; // 0 = no bonus slot; mints added per claimed tokenId
        address bonusToken; // ERC721
        uint256 accessThreshold; // raw token units (ERC20 decimals are the creator's to convert)
    }

    struct MintPass {
        uint256 deadline; // inclusive
        bytes sig; // 65-byte ECDSA signature of mintPassDigest(drop, to, deadline) by Gate.signer
    }

    bytes32 public constant MINT_PASS_TYPEHASH = keccak256("MintPass(address drop,address to,uint256 deadline)");

    struct Permit {
        uint256 value;
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    address public immutable controller;
    address public immutable redeemer;
    address public immutable protocolRewards;
    address public immutable treasury; // D92: receives the whole mint fee (ProtocolRewards balance)
    address public immutable usdc;
    address public immutable weth;
    address public immutable clFactory1;
    address public immutable clFactory2;
    address public immutable poolImpl1; // P29
    address public immutable poolImpl2;
    address public immutable converter; // P40: the Redeemer's StockConverter (feed floor)

    mapping(address drop => Sale) internal _sales;
    mapping(address drop => uint256) public minted;
    mapping(address drop => mapping(address to => uint256)) public mintedTo;
    mapping(address drop => Gate) internal _gates;

    // Funding swap in flight (ETH path): the WETH/USDC pool and the budget it may take.
    address transient _ethPool;
    uint256 transient _maxIn;
    uint256 transient _paid;
    // Group swap in flight (P31): the pool, the exact USDC it is owed, where the stock lands.
    address transient _legPool;
    address transient _legStock;
    address transient _legWallet;
    uint256 transient _legUsdc;
    uint256 transient _legBefore;
    uint256 transient _legMin;
    uint256 transient _legGot;
    bool transient _passed; // set by a valid pass, read and cleared by the next _open

    // D101, after every earlier slot (the SDK's phantom-Sale slot is fixed, see mint.ts SALES_SLOT).
    address public feeWaiverAdmin; // the Treasury at deploy; set only by the Treasury; 0 = list frozen
    mapping(address creator => bool) public feeWaiverOf;

    // Holder gate (K15), after every earlier slot (the SDK's phantom-Sale slot stays fixed).
    mapping(address drop => Rules) internal _rules;
    mapping(address drop => mapping(address to => uint256)) public bonusOf; // extra mints a wallet has claimed
    mapping(address drop => mapping(uint256 id => bool)) public bonusUsed; // tokenId already claimed on this drop

    /// Gas a creator-chosen token may spend in one read (a USDC-style proxy balanceOf is ~10-30k).
    uint256 internal constant HOLDER_GAS = 100_000;
    uint256 public constant MAX_BONUS_IDS = 50;
    bytes4 internal constant BALANCE_OF = 0x70a08231;
    bytes4 internal constant OWNER_OF = 0x6352211e;
    bytes4 internal constant SUPPORTS_INTERFACE = 0x01ffc9a7;
    bytes4 internal constant ERC721_INTERFACE = 0x80ac58cd;

    event SaleConfigured(
        address indexed drop, uint256 priceUsdc, uint64 start, uint64 end, uint32 maxPerAddress, bool feeWaived
    );
    event FeeWaiverSet(address indexed creator, bool on);
    event FeeWaiverAdminSet(address indexed prev, address indexed next);
    event GateSet(address indexed drop, address signer, uint64 until, uint32 maxPerAddress);
    event GateRulesSet(
        address indexed drop,
        address accessToken,
        uint8 accessKind,
        uint256 accessThreshold,
        address bonusToken,
        uint32 bonusExtra
    );
    event BonusClaimed(address indexed drop, address indexed to, address token, uint256 tokenId, uint32 extra);
    event GateClosed(address indexed drop, uint64 until);
    /// P17: once per mint; the stock per group is in the Redeemer's MintCredited /
    /// MintBackingDeferred of the same transaction.
    event StockMinted(
        address indexed drop,
        address indexed to,
        address indexed payer,
        uint256 firstTokenId,
        uint256 qty,
        uint8 payAsset,
        uint256 paid,
        uint256 fee // D101: the wei this mint paid to the Treasury (0 on a waived drop)
    );

    error NotController(address caller);
    error AlreadyConfigured(address drop);
    error BadSale();
    error NoSale(address drop);
    error SaleClosed(uint64 start, uint64 end);
    error ZeroQuantity();
    error OverLimit(uint256 have, uint256 max);
    error WrongFee(uint256 value, uint256 fee);
    error PoolNotCanonical(address pool);
    error BadCallback(address caller);
    error PartialFill(uint256 got, uint256 want);
    error OverMaxIn(uint256 owed, uint256 maxIn);
    /// Raised inside a group's callback: the group falls back to USDC (P12, P31).
    error BelowMinOut(address stock, uint256 got, uint256 minOut, uint256 paid);
    error RefundFailed();
    error ZeroAddress();
    error NotCreator(address caller);
    error BadGate();
    error GateAlreadySet(address drop);
    error Gated();
    error BadPass();
    error PassExpired(uint256 deadline);
    error BadArrays();
    error InsufficientGasForLeg(uint256 have, uint256 need);
    error LegOutOfGas(address pool);
    error UsdcDrift(uint256 before, uint256 afterMint);
    error NotTreasury(address caller);
    error NotFeeWaiverAdmin(address caller);
    error NotFeeWaiver(address creator);
    error BadRules();
    error RulesAlreadySet(address drop);
    error NoBonus(address drop);
    error BonusUsed(address drop, uint256 id);
    error NotTokenOwner(address drop, uint256 id);
    error NotHolder(address token, uint256 threshold);

    constructor(
        address controller_,
        address redeemer_,
        address protocolRewards_,
        address treasury_,
        address usdc_,
        address weth_,
        address clFactory1_,
        address clFactory2_
    ) EIP712("YolkoMinter", "1") {
        if (
            controller_ == address(0) || redeemer_ == address(0) || protocolRewards_ == address(0)
                || treasury_ == address(0) || usdc_ == address(0) || weth_ == address(0) || clFactory1_ == address(0)
                || clFactory2_ == address(0)
        ) revert ZeroAddress();
        controller = controller_;
        redeemer = redeemer_;
        protocolRewards = protocolRewards_;
        treasury = treasury_;
        usdc = usdc_;
        weth = weth_;
        clFactory1 = clFactory1_;
        clFactory2 = clFactory2_;
        poolImpl1 = CLPools.implOf(clFactory1_);
        poolImpl2 = CLPools.implOf(clFactory2_);
        converter = IRedeemerMint(redeemer_).converter(); // the Redeemer is deployed first
        feeWaiverAdmin = treasury_; // D101 K6: no new constructor parameter
    }

    /// @notice DropController only, once per drop, in the createDrop transaction.
    function configure(address drop, Sale calldata s) external {
        if (msg.sender != controller) revert NotController(msg.sender);
        if (_sales[drop].end != 0) revert AlreadyConfigured(drop);
        if (s.end <= s.start || s.creator == address(0) || s.wallet == address(0)) revert BadSale();
        if (s.feeWaived && !feeWaiverOf[s.creator]) revert NotFeeWaiver(s.creator);
        _sales[drop] = s;
        emit SaleConfigured(drop, s.priceUsdc, s.start, s.end, s.maxPerAddress, s.feeWaived);
    }

    function saleOf(address drop) external view returns (Sale memory) {
        return _sales[drop];
    }

    /// @notice D101: the fee a mint of `qty` on `drop` pays (MINT_FEE × qty, 0 on a waived drop).
    function feeOf(address drop, uint256 qty) external view returns (uint256) {
        return _feeOf(_sales[drop], qty);
    }

    // ------------------------------------------------------------------ fee waiver (D101)

    /// @notice D101 K6: the Treasury names the list admin; 0 freezes the list.
    function setFeeWaiverAdmin(address next) external {
        if (msg.sender != treasury) revert NotTreasury(msg.sender);
        emit FeeWaiverAdminSet(feeWaiverAdmin, next);
        feeWaiverAdmin = next;
    }

    /// @notice D101 K2: only read at configure; an existing drop keeps its Sale.
    function setFeeWaiver(address creator, bool on) external {
        if (msg.sender != feeWaiverAdmin || msg.sender == address(0)) revert NotFeeWaiverAdmin(msg.sender);
        feeWaiverOf[creator] = on;
        emit FeeWaiverSet(creator, on);
    }

    // ------------------------------------------------------------------ holder gate (K15-K17)

    /// @notice DropController only, once per drop, in the createDrop transaction right after
    /// `configure`. Fixed for good: no setter, no second call.
    function setRules(address drop, Rules calldata r) external {
        if (msg.sender != controller) revert NotController(msg.sender);
        Sale storage s = _sales[drop];
        if (s.end == 0) revert NoSale(drop);
        Rules storage cur = _rules[drop];
        if (cur.accessToken != address(0) || cur.bonusExtra != 0) revert RulesAlreadySet(drop);
        bool access = r.accessToken != address(0);
        bool bonus = r.bonusToken != address(0) || r.bonusExtra != 0;
        if (!access && !bonus) revert BadRules();
        if (access) {
            if (r.accessThreshold == 0 || (r.accessKind != 1 && r.accessKind != 2)) revert BadRules();
            if (r.accessKind == 2 && !_is721(r.accessToken)) revert BadRules();
            (bool ok,) = _staticWord(r.accessToken, abi.encodeWithSelector(BALANCE_OF, address(this)));
            if (!ok) revert BadRules();
        } else if (r.accessKind != 0 || r.accessThreshold != 0) {
            revert BadRules();
        }
        // a bonus raises a cap, so the sale needs one; an unlimited sale has nothing to raise
        if (bonus) {
            if (r.bonusToken == address(0) || r.bonusExtra == 0 || s.maxPerAddress == 0) revert BadRules();
            if (!_is721(r.bonusToken)) revert BadRules();
        }
        _rules[drop] = r;
        emit GateRulesSet(drop, r.accessToken, r.accessKind, r.accessThreshold, r.bonusToken, r.bonusExtra);
    }

    function rulesOf(address drop) external view returns (Rules memory) {
        return _rules[drop];
    }

    /// @notice Credits msg.sender `extra` more mints per tokenId it owns, once per (drop, tokenId):
    /// a Spirit that moves to another wallet earns nothing more on this drop. All ids or none.
    function claimBonus(address drop, uint256[] calldata ids) external nonReentrant {
        Rules storage r = _rules[drop];
        uint32 extra = r.bonusExtra;
        if (extra == 0) revert NoBonus(drop);
        Sale storage s = _sales[drop];
        if (block.timestamp >= s.end) revert SaleClosed(s.start, s.end);
        uint256 n = ids.length;
        if (n == 0 || n > MAX_BONUS_IDS) revert BadArrays();
        address token = r.bonusToken;
        for (uint256 i; i < n; i++) {
            uint256 id = ids[i];
            if (bonusUsed[drop][id]) revert BonusUsed(drop, id);
            (bool ok, uint256 owner) = _staticWord(token, abi.encodeWithSelector(OWNER_OF, id));
            if (!ok || owner != uint256(uint160(msg.sender))) revert NotTokenOwner(drop, id);
            bonusUsed[drop][id] = true;
            emit BonusClaimed(drop, msg.sender, token, id, extra);
        }
        bonusOf[drop][msg.sender] += n * extra;
    }

    /// @dev One word from a creator-chosen token: gas-capped staticcall, at least 32 bytes back
    /// (only the first word is copied, so a huge returndata costs nothing), else `ok` is false.
    function _staticWord(address token, bytes memory data) private view returns (bool ok, uint256 word) {
        uint256 cap = HOLDER_GAS;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            ok := staticcall(cap, token, add(data, 32), mload(data), ptr, 32)
            if lt(returndatasize(), 32) { ok := 0 }
            if ok { word := mload(ptr) }
        }
    }

    function _is721(address token) private view returns (bool) {
        (bool ok, uint256 w) = _staticWord(token, abi.encodeWithSelector(SUPPORTS_INTERFACE, ERC721_INTERFACE));
        return ok && w == 1;
    }

    /// @dev Access slot: reverts NotHolder unless `to` holds the threshold.
    function _checkAccess(address drop, address to) private view returns (uint256 bonus) {
        Rules storage r = _rules[drop];
        address token = r.accessToken;
        if (token != address(0)) {
            (bool ok, uint256 bal) = _staticWord(token, abi.encodeWithSelector(BALANCE_OF, to));
            uint256 need = r.accessThreshold;
            if (!ok || bal < need) revert NotHolder(token, need);
        }
        if (r.bonusExtra != 0) bonus = bonusOf[drop][to];
    }

    // ------------------------------------------------------------------ gate

    /// @notice The drop's creator only, once, before the sale starts:
    /// start < until <= end, signer != 0, 0 < maxPerAddress <= sale limit (any non-zero when
    /// the sale is unlimited). Never 0 (F1.5): a pass has no nonce, so the window limit is
    /// what bounds its reuse.
    function setGate(address drop, address signer, uint64 until, uint32 maxPerAddress) external {
        Sale storage s = _creatorSale(drop);
        if (_gates[drop].signer != address(0)) revert GateAlreadySet(drop);
        if (
            signer == address(0) || block.timestamp >= s.start || until <= s.start || until > s.end
                || maxPerAddress == 0 || (s.maxPerAddress != 0 && maxPerAddress > s.maxPerAddress)
        ) revert BadGate();
        _gates[drop] = Gate(signer, until, maxPerAddress);
        emit GateSet(drop, signer, until, maxPerAddress);
    }

    /// @notice The drop's creator: ends the window now (never widens it).
    function closeGate(address drop) external {
        _creatorSale(drop);
        Gate storage g = _gates[drop];
        if (g.signer == address(0)) revert BadGate();
        if (block.timestamp < g.until) g.until = uint64(block.timestamp);
        emit GateClosed(drop, g.until);
    }

    function gateOf(address drop) external view returns (Gate memory) {
        return _gates[drop];
    }

    function mintPassDigest(address drop, address to, uint256 deadline) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(MINT_PASS_TYPEHASH, drop, to, deadline)));
    }

    /// @notice mintWithUsdc with a mint pass (needed while the drop's gate is open).
    function mintWithUsdcPass(address drop, uint256 qty, address to, Legs calldata legs, MintPass calldata pass)
        external
        payable
        nonReentrant
        returns (Minted memory r)
    {
        _usePass(drop, to, pass);
        r = _mintWithUsdc(drop, qty, to, legs);
    }

    /// @notice mintWithUsdcPermit with a mint pass.
    function mintWithUsdcPermitPass(
        address drop,
        uint256 qty,
        address to,
        Legs calldata legs,
        Permit calldata p,
        MintPass calldata pass
    ) external payable nonReentrant returns (Minted memory r) {
        _usePass(drop, to, pass);
        _permit(usdc, p);
        r = _mintWithUsdc(drop, qty, to, legs);
    }

    /// @notice mintWithEth with a mint pass.
    function mintWithEthPass(
        address drop,
        uint256 qty,
        address to,
        address ethUsdcPool,
        Legs calldata legs,
        MintPass calldata pass
    ) external payable nonReentrant returns (Minted memory r) {
        _usePass(drop, to, pass);
        r = _mintWithEth(drop, qty, to, ethUsdcPool, legs);
    }

    // ------------------------------------------------------------------ mint

    /// @notice Takes exactly `priceUsdc * qty` USDC of msg.sender and buys each touched
    /// stock group with its share. msg.value = feeOf(drop, qty) (D101). A free drop (D94) takes no
    /// USDC, swaps nothing and reads neither `legs` nor any pool.
    function mintWithUsdc(address drop, uint256 qty, address to, Legs calldata legs)
        external
        payable
        nonReentrant
        returns (Minted memory r)
    {
        r = _mintWithUsdc(drop, qty, to, legs);
    }

    /// @notice As mintWithUsdc, with USDC's EIP-2612 permit for msg.sender in the same call.
    function mintWithUsdcPermit(address drop, uint256 qty, address to, Legs calldata legs, Permit calldata p)
        external
        payable
        nonReentrant
        returns (Minted memory r)
    {
        _permit(usdc, p);
        r = _mintWithUsdc(drop, qty, to, legs);
    }

    /// @notice R-14: buys exactly `priceUsdc * qty` USDC with ETH on `ethUsdcPool` (one
    /// swap, P7), then the groups as mintWithUsdc. msg.value = fee * qty + budget; spends at
    /// most the budget (a free drop needs none and reads no pool) and refunds the rest.
    function mintWithEth(address drop, uint256 qty, address to, address ethUsdcPool, Legs calldata legs)
        external
        payable
        nonReentrant
        returns (Minted memory r)
    {
        r = _mintWithEth(drop, qty, to, ethUsdcPool, legs);
    }

    /// @dev Slipstream / UniswapV3 callback, one mode per swap in flight (P14):
    ///  - a group leg: only its stock pool, owed exactly `_legUsdc` USDC, paid from this
    ///    contract's balance after the stock that reached the wallet clears the floor
    ///    (P27/P31: a revert here undoes the swap and the group falls back);
    ///  - the ETH funding swap: only the WETH/USDC pool, at most `_maxIn` WETH.
    /// Each mode answers one callback (its pool is cleared on entry), so a nested or
    /// repeated call, or one from the other pool, is BadCallback. MM-4: only the pool and
    /// the result are cleared after a swap; the other leg fields stay until the next leg
    /// rewrites them all, and no callback reads them without its pool set.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address lp = _legPool;
        if (msg.sender == lp && lp != address(0)) {
            _legPool = address(0);
            address stock = _legStock;
            int256 d = usdc < stock ? amount0Delta : amount1Delta; // P30
            uint256 owed = d > 0 ? uint256(d) : 0;
            uint256 want = _legUsdc;
            if (owed != want) revert PartialFill(owed, want);
            uint256 got = IERC20(stock).balanceOf(_legWallet) - _legBefore; // Assumption 7: paid out first
            if (got < _legMin) revert BelowMinOut(stock, got, _legMin, owed);
            _legGot = got;
            IERC20(usdc).safeTransfer(msg.sender, owed);
            return;
        }
        address ep = _ethPool;
        if (msg.sender == ep && ep != address(0)) {
            _ethPool = address(0);
            uint256 owedWeth = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
            if (owedWeth > _maxIn) revert OverMaxIn(owedWeth, _maxIn);
            _paid = owedWeth;
            IWETH(weth).deposit{value: owedWeth}();
            IERC20(weth).safeTransfer(msg.sender, owedWeth);
            return;
        }
        revert BadCallback(msg.sender);
    }

    // ------------------------------------------------------------------ internals

    function _mintWithUsdc(address drop, uint256 qty, address to, Legs calldata legs)
        internal
        returns (Minted memory r)
    {
        (Sale storage s, uint256 usdcIn) = _open(drop, qty, to);
        _exactFee(s, qty);
        uint256 before = IERC20(usdc).balanceOf(address(this)); // P15
        if (usdcIn != 0) IERC20(usdc).safeTransferFrom(msg.sender, address(this), usdcIn);
        r.paid = usdcIn;
        (r.stockIn, r.fallbackMask) = _groups(drop, s, qty, legs);
        r.firstTokenId = _finish(drop, s, qty, to, r, PAY_USDC, before);
    }

    function _mintWithEth(address drop, uint256 qty, address to, address ethUsdcPool, Legs calldata legs)
        internal
        returns (Minted memory r)
    {
        (Sale storage s, uint256 usdcIn) = _open(drop, qty, to);
        uint256 budget = _ethBudget(s, qty, usdcIn);
        uint256 before = IERC20(usdc).balanceOf(address(this)); // P15
        if (usdcIn != 0) r.paid = _fundEth(ethUsdcPool, usdcIn, budget);
        (r.stockIn, r.fallbackMask) = _groups(drop, s, qty, legs);
        r.firstTokenId = _finish(drop, s, qty, to, r, PAY_ETH, before);
        if (budget != r.paid) {
            (bool ok,) = msg.sender.call{value: budget - r.paid}("");
            if (!ok) revert RefundFailed();
        }
    }

    /// @dev ETH path: msg.value = fee + budget; a priced drop needs a budget, a free one none.
    function _ethBudget(Sale storage s, uint256 qty, uint256 usdcIn) internal view returns (uint256) {
        uint256 fee = _feeOf(s, qty);
        if (msg.value < fee || (usdcIn != 0 && msg.value == fee)) revert WrongFee(msg.value, fee);
        return msg.value - fee;
    }

    /// @dev P7/P14: one exact-output WETH -> `usdcIn` USDC swap, paid here; returns the wei spent.
    function _fundEth(address pool, uint256 usdcIn, uint256 budget) internal returns (uint256 paid) {
        _checkPool(pool, weth, usdc);
        _ethPool = pool;
        _maxIn = budget;
        bool wethIs0 = weth < usdc; // P30
        (int256 a0, int256 a1) = ICLPool(pool).swap(
            address(this),
            wethIs0,
            -int256(usdcIn),
            wethIs0 ? CLMath.MIN_SQRT_RATIO_PLUS_ONE : CLMath.MAX_SQRT_RATIO_MINUS_ONE,
            ""
        );
        _ethPool = address(0);
        int256 usdcOut = wethIs0 ? a1 : a0;
        if (usdcOut != -int256(usdcIn)) revert PartialFill(uint256(-usdcOut), usdcIn);
        paid = _paid;
        _paid = 0;
    }

    /// @dev Swaps every touched group (P28: untouched entries are not read); returns what
    /// each brought and the groups that fell back, whose USDC the Redeemer may then pull.
    function _groups(address drop, Sale storage s, uint256 qty, Legs calldata legs)
        internal
        returns (uint256[] memory stockIn, uint256 mask)
    {
        if (s.priceUsdc == 0) return (stockIn, 0); // D94
        address[] memory st = IRedeemerMint(redeemer).stocksOf(drop);
        uint256 k = st.length;
        if (legs.pools.length != k || legs.minStockOutPerToken.length != k) revert BadArrays();
        stockIn = new uint256[](k);
        uint256 first = minted[drop] + 1; // == Redeemer's minted + 1 == the drop's next id (I2)
        uint256 deferred;
        for (uint256 j; j < k; j++) {
            uint256 n = StockGroups.count(first, qty, k, j);
            if (n == 0) continue;
            uint256 got = _group(legs, j, st[j], s, n);
            if (got != 0) {
                stockIn[j] = got;
            } else {
                mask |= 1 << j;
                deferred += uint256(s.priceUsdc) * n;
            }
        }
        if (deferred != 0) IERC20(usdc).forceApprove(redeemer, deferred);
    }

    /// @dev Group j's leg: `priceUsdc * n` USDC, floor max(minStockOutPerToken[j] * n, n) (P27).
    function _group(Legs calldata legs, uint256 j, address stock, Sale storage s, uint256 n)
        internal
        returns (uint256)
    {
        uint256 minOut = legs.minStockOutPerToken[j] * n;
        return _leg(legs.pools[j], stock, s.wallet, uint256(s.priceUsdc) * n, minOut < n ? n : minOut);
    }

    /// @dev One group: exact-input `usdcIn` USDC -> stock into `wallet`. Returns the stock
    /// that arrived (>= max(minOut, feed floor) >= 1), or 0 when the floor cannot be read
    /// or the swap reverted (P12 fallback). The pool must be canonical and the leg must
    /// have its full gas; a leg that burned (nearly, MM-2) all of LEG_GAS reverts the mint
    /// (P26), so a starved call cannot pass for a failed pool. D104: the swap is price-limited
    /// near the floor (CLMath.legLimit: where the average equals the floor), so a pool that
    /// cannot fill there (one-sided, emptied, pushed) stops early and falls back instead of
    /// scanning to the ratio limit.
    function _leg(address pool, address stock, address wallet, uint256 usdcIn, uint256 minOut)
        internal
        returns (uint256 got)
    {
        _checkPool(pool, usdc, stock);
        uint256 need = LEG_GAS * 64 / 63 + FLOOR_GAS + LEG_RESERVE;
        if (gasleft() < need) revert InsufficientGasForLeg(gasleft(), need);
        try IStockFloor(converter).stockFloor{gas: FLOOR_GAS}(stock, usdcIn) returns (uint256 floor) {
            if (floor > minOut) minOut = floor;
        } catch {
            return 0; // P39: no usable floor, the group waits as USDC
        }
        bool usdcIs0 = usdc < stock; // P30
        _legPool = pool;
        _legStock = stock;
        _legWallet = wallet;
        _legUsdc = usdcIn;
        _legMin = minOut;
        _legBefore = IERC20(stock).balanceOf(wallet);
        uint160 lim = CLMath.legLimit(pool, usdcIs0, usdcIn, minOut);
        uint256 g0 = gasleft();
        try ICLPool(pool).swap{gas: LEG_GAS}(
            wallet,
            usdcIs0,
            int256(usdcIn),
            lim, // D104: stop near the floor, never scan to the ratio limit
            ""
        ) {
            got = _legGot;
        } catch {
            if (g0 - gasleft() >= LEG_OOG) revert LegOutOfGas(pool);
        }
        _legPool = address(0);
        _legGot = 0;
    }

    /// @dev Sale checks R-6: configured, window, qty, per-recipient limit (YolkoMinter's own counter).
    /// Gate: while open, only after a valid pass (_passed, consumed here), and the
    /// window limit on the same counter. The counter runs whenever either limit exists.
    function _open(address drop, uint256 qty, address to) internal returns (Sale storage s, uint256 usdcIn) {
        bool passed = _passed;
        _passed = false;
        s = _sales[drop];
        if (s.end == 0) revert NoSale(drop);
        if (qty == 0) revert ZeroQuantity();
        if (block.timestamp < s.start || block.timestamp >= s.end) revert SaleClosed(s.start, s.end);
        uint256 bonus = _checkAccess(drop, to); // holder gate: access slot, and the claimed bonus (0 without rules)
        Gate storage g = _gates[drop];
        bool gated = g.signer != address(0) && block.timestamp < g.until;
        if (gated && !passed) revert Gated();
        if (s.maxPerAddress != 0 || g.signer != address(0)) {
            uint256 n = mintedTo[drop][to] + qty;
            // CR-41 / D102: the window limit is the only bound on a nonce-less pass, so a bonus never lifts it
            if (gated && g.maxPerAddress != 0 && n > g.maxPerAddress) revert OverLimit(n, g.maxPerAddress);
            if (s.maxPerAddress != 0 && n > s.maxPerAddress + bonus) revert OverLimit(n, s.maxPerAddress + bonus);
            mintedTo[drop][to] = n;
        }
        usdcIn = uint256(s.priceUsdc) * qty;
    }

    function _creatorSale(address drop) internal view returns (Sale storage s) {
        s = _sales[drop];
        if (s.end == 0) revert NoSale(drop);
        if (msg.sender != s.creator) revert NotCreator(msg.sender);
    }

    /// @dev While the gate is open: deadline not passed and signed by gate.signer for
    /// (drop, to). Outside the window the pass is not read (the entry acts as the plain one).
    function _usePass(address drop, address to, MintPass calldata pass) internal {
        Gate storage g = _gates[drop];
        if (g.signer == address(0) || block.timestamp >= g.until) return;
        if (pass.deadline < block.timestamp) revert PassExpired(pass.deadline);
        (address got, ECDSA.RecoverError err,) = ECDSA.tryRecover(mintPassDigest(drop, to, pass.deadline), pass.sig);
        if (err != ECDSA.RecoverError.NoError || got != g.signer) revert BadPass();
        _passed = true;
    }

    function _exactFee(Sale storage s, uint256 qty) internal view {
        uint256 fee = _feeOf(s, qty);
        if (msg.value != fee) revert WrongFee(msg.value, fee);
    }

    /// @dev D92/D101: MINT_FEE × qty, all to the Treasury; 0 on a waived drop.
    function _feeOf(Sale storage s, uint256 qty) internal view returns (uint256) {
        return s.feeWaived ? 0 : MINT_FEE * qty;
    }

    /// @dev Books (the Redeemer pulls the fallen-back USDC here), mints, pays the fee, then
    /// P15: this contract's USDC is back to what it held before the funding step.
    function _finish(
        address drop,
        Sale storage s,
        uint256 qty,
        address to,
        Minted memory r,
        uint8 payAsset,
        uint256 usdcBefore
    ) internal returns (uint256 firstTokenId) {
        minted[drop] += qty;
        IRedeemerMint(redeemer).creditMint(drop, qty, r.stockIn, r.fallbackMask);
        firstTokenId = IYolkoDropMint(drop).mint(to, qty);
        // D92: the whole fee to the Treasury (its ProtocolRewards balance); D101: none when waived.
        uint256 fee = _feeOf(s, qty);
        if (fee != 0) IProtocolRewardsDeposit(protocolRewards).deposit{value: fee}(treasury, bytes4(0), "");
        uint256 usdcAfter = IERC20(usdc).balanceOf(address(this));
        if (usdcAfter != usdcBefore) revert UsdcDrift(usdcBefore, usdcAfter);
        emit StockMinted(drop, to, msg.sender, firstTokenId, qty, payAsset, r.paid, fee);
    }

    /// @dev R-7: a failed permit (front-run, bad domain, no permit) is ignored; the
    /// transferFrom that follows enforces the allowance.
    function _permit(address token, Permit calldata p) internal {
        try IERC20Permit(token).permit(msg.sender, address(this), p.value, p.deadline, p.v, p.r, p.s) {} catch {}
    }

    /// @dev D24/P29: the pool must be CL1's or CL2's pool for this pair at its own tickSpacing.
    function _checkPool(address pool, address a, address b) internal view {
        CLPools.check(pool, a, b, clFactory1, poolImpl1, clFactory2, poolImpl2);
    }
}
