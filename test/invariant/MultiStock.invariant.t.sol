// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Backed721Setup, I721, IPRBalance} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {DropController} from "../../src/DropController.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockWETH, MockUSDC} from "../utils/MockTokens.sol";
import {MockCLPool, MockFeed} from "../utils/MockCL.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {StockGroups} from "../../src/lib/StockGroups.sol";

/// D99 F2.1: random walks over multi-stock drops. One creator, two drops sharing stocks
/// (A: stocks 0..4, k = 5; B: stocks 2..4, k = 3), so one wallet books one stock for two
/// drops. Pools go down and up again (P12/P13 fallback), mints by USDC and ETH with qty
/// 1..12 (groups of uneven size), royalty, harvest/convert along the token's own stock
/// (a fallback token's pending USDC included, Internal 8), redeem, stranded burn,
/// withdraw per stock, claim with one stock blocked for the creator, top-ups naming a stock.
contract MultiStockHandler is Test {
    Redeemer immutable r;
    YolkoMinter immutable m;
    MockUSDC immutable usdc;
    MockWETH immutable weth;
    address immutable ethPool;
    MockFeed immutable feed;
    address public immutable creator;

    address[] public stocks; // all stocks, index = pool index
    address[] public pools;
    address[2] public drops;
    address[5] public actors; // 4 holders + the creator (B20 blocking targets)

    mapping(address => uint256) public stockIn; // per stock: entered custody (mint + conversion + top-up)
    mapping(address => uint256) public lastId;
    mapping(address => uint256) public burned;
    uint256 public fallbackGroups; // groups that fell back (a run without any proves nothing)
    uint256 public creditedGroups;
    uint256 public fallbackConverted; // a fallback token's pending USDC turned into stock
    uint256 public topUpOk;
    uint256 public wrongStockTopUpOk; // P16: must stay 0
    uint256 public claimDeferred; // StockClaimDeferred seen (creator blocked on one stock)
    uint256 public floorFallbacks; // fell back with the pool up (feed floor, P35)
    uint256 public belowFloorCredited; // P35: must stay 0

    constructor(
        Redeemer r_,
        YolkoMinter m_,
        MockUSDC u_,
        MockWETH w_,
        address ep,
        MockFeed f,
        address creator_,
        address[] memory stocks_,
        address[] memory pools_,
        address[2] memory ds
    ) {
        (r, m, usdc, weth, ethPool, feed, creator) = (r_, m_, u_, w_, ep, f, creator_);
        stocks = stocks_;
        pools = pools_;
        drops = ds;
        for (uint256 i; i < 4; i++) {
            actors[i] = makeAddr(string.concat("mh", vm.toString(i)));
        }
        actors[4] = creator_;
    }

    function stocksLength() external view returns (uint256) {
        return stocks.length;
    }

    function _d(uint256 seed) internal view returns (address) {
        return drops[seed % 2];
    }

    function _h(uint256 seed) internal view returns (address) {
        return actors[seed % 4];
    }

    function _poolOf(address s) internal view returns (address) {
        for (uint256 i; i < stocks.length; i++) {
            if (stocks[i] == s) return pools[i];
        }
        revert("no pool");
    }

    function _tokenStock(address dr, uint256 id) internal view returns (address s) {
        (s,) = r.backingOf(dr, id);
    }

    function _legs(address dr) internal view returns (YolkoMinter.Legs memory l) {
        address[] memory st = r.stocksOf(dr);
        l.pools = new address[](st.length);
        l.minStockOutPerToken = new uint256[](st.length);
        for (uint256 j; j < st.length; j++) {
            l.pools[j] = _poolOf(st[j]);
        }
    }

    // ---- F1.8 (a) fee and (b) creator conservation ghosts
    uint256 public feeSum; // Σ StockMinted.fee
    uint256 public qtySum; // Σ qty minted (no drop here is fee-waived)
    uint256 public mintConservationBreaks; // (b): must stay 0
    uint256 public ethMints;

    /// USDC and ETH balances around one mint (struct: the legacy pipeline's stack limit).
    struct Snap {
        uint256 pools; // Σ USDC in the stock pools (credited groups pay here)
        uint256 redeemer; // USDC in the Redeemer (creator share of a fallback group)
        uint256 payees; // Σ USDC on the new ids' payees (backing share of a fallback group)
        uint256 accrued; // accruedUsdc(drop)
        uint256 ethPoolUsdc;
        uint256 ethPoolWeth;
        uint256 payerEth;
        uint256 holdUsdc; // minter + converter USDC (must not move)
    }

    function _snap(address dr, uint256 first, uint256 q, address payer) internal view returns (Snap memory s) {
        for (uint256 i; i < pools.length; i++) {
            s.pools += usdc.balanceOf(pools[i]);
        }
        s.redeemer = usdc.balanceOf(address(r));
        for (uint256 id = first; id < first + q; id++) {
            s.payees += usdc.balanceOf(r.payeeOf(dr, id));
        }
        s.accrued = r.accruedUsdc(dr);
        s.ethPoolUsdc = usdc.balanceOf(ethPool);
        s.ethPoolWeth = weth.balanceOf(ethPool);
        s.payerEth = payer.balance;
        s.holdUsdc = usdc.balanceOf(address(m)) + usdc.balanceOf(r.converter());
    }

    function mint(uint256 ds, uint256 hs, uint256 q, bool viaEth) external {
        address dr = _d(ds);
        address h = _h(hs);
        q = bound(q, 1, 12);
        uint256 fee = m.MINT_FEE() * q;
        uint256 pay = uint256(m.saleOf(dr).priceUsdc) * q;
        vm.deal(h, h.balance + fee + 1 ether);
        if (!viaEth) usdc.mint(h, pay);
        uint256 first = m.minted(dr) + 1;
        Snap memory b = _snap(dr, first, q, h);
        vm.recordLogs();
        vm.startPrank(h);
        YolkoMinter.Minted memory x;
        if (!viaEth) {
            usdc.approve(address(m), pay);
            x = m.mintWithUsdc{value: fee}(dr, q, h, _legs(dr));
        } else {
            x = m.mintWithEth{value: fee + 1 ether}(dr, q, h, ethPool, _legs(dr));
            ethMints++;
        }
        vm.stopPrank();
        _checkConservation(dr, q, viaEth, pay, fee, x, b, _snap(dr, first, q, h));
        address[] memory st = r.stocksOf(dr);
        uint256 price = m.saleOf(dr).priceUsdc;
        for (uint256 j; j < st.length; j++) {
            stockIn[st[j]] += x.stockIn[j];
            if (x.fallbackMask & (1 << j) != 0) {
                fallbackGroups++;
                if (!MockCLPool(_poolOf(st[j])).down()) floorFallbacks++;
            } else if (x.stockIn[j] != 0) {
                creditedGroups++;
                // P35: a credited group bought at least the feed floor of its USDC
                uint256 n = StockGroups.count(x.firstTokenId, q, st.length, j);
                if (x.stockIn[j] < StockConverter(r.converter()).stockFloor(st[j], price * n)) belowFloorCredited++;
            }
        }
        lastId[dr] = x.firstTokenId + q - 1;
    }

    /// (a) the fee of the emitted StockMinted is MINT_FEE × qty; (b) the price splits with
    /// nothing created or left behind: credited groups' USDC into their pools, fallback
    /// groups' USDC as the creator share (accruedUsdc, in the Redeemer) plus the backing share
    /// (pendingUsdc, on the new ids' payees); YolkoMinter and the converter keep none. ETH:
    /// the payer pays fee + the WETH the funding swap took, which bought exactly the price.
    function _checkConservation(
        address dr,
        uint256 q,
        bool viaEth,
        uint256 pay,
        uint256 fee,
        YolkoMinter.Minted memory x,
        Snap memory b,
        Snap memory a
    ) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != YolkoMinter.StockMinted.selector) continue;
            (,,,, uint256 f) = abi.decode(logs[i].data, (uint256, uint256, uint8, uint256, uint256));
            if (f != fee) mintConservationBreaks++;
            feeSum += f;
            seen++;
        }
        if (seen != 1) mintConservationBreaks++;
        qtySum += q;
        uint256 pend;
        for (uint256 id = x.firstTokenId; id < x.firstTokenId + q; id++) {
            pend += r.pendingUsdc(dr, id);
        }
        uint256 credited;
        uint256 price = m.saleOf(dr).priceUsdc;
        address[] memory st = r.stocksOf(dr);
        for (uint256 j; j < st.length; j++) {
            if (x.fallbackMask & (1 << j) == 0) credited += price * StockGroups.count(x.firstTokenId, q, st.length, j);
        }
        uint256 creatorShare = a.accrued - b.accrued;
        if (a.pools - b.pools != credited) mintConservationBreaks++;
        if (a.redeemer - b.redeemer != creatorShare) mintConservationBreaks++;
        if (a.payees - b.payees != pend) mintConservationBreaks++;
        if (credited + creatorShare + pend != pay) mintConservationBreaks++;
        if (a.holdUsdc != b.holdUsdc) mintConservationBreaks++;
        if (viaEth) {
            uint256 spent = a.ethPoolWeth - b.ethPoolWeth;
            if (b.ethPoolUsdc - a.ethPoolUsdc != pay) mintConservationBreaks++;
            if (b.payerEth - a.payerEth != fee + spent || x.paid != spent) mintConservationBreaks++;
        } else if (x.paid != pay || b.payerEth - a.payerEth != fee) {
            mintConservationBreaks++;
        }
    }

    // ---- F1.8 (c) donations (Premise 15): straight transfers to every contract on the path
    uint256 public constant T_MINTER = 0;
    uint256 public constant T_CONVERTER = 1;
    uint256 public constant T_WALLET = 2;
    uint256 public constant T_REDEEMER = 3;
    uint256 public constant T_PAYEE = 4;
    mapping(address => uint256) public donatedUsdc; // target -> USDC that stays
    mapping(address => uint256) public donatedWeth; // target -> WETH that stays
    mapping(address => mapping(address => uint256)) public donatedStock; // stock -> target -> amount
    mapping(address => uint256) public payeeStock; // stock -> Σ donated to payees
    uint256 public unsweptEth; // ETH donated to the creator wallet, not swept yet
    uint256 public ethAcceptedByRejecter; // ETH that the minter, converter or Redeemer took: must stay 0
    uint256 public sweepMismatch; // sweepUnattributed paid other than the donation: must stay 0
    uint256 public donations;
    uint256 public probeMints; // a USDC mint right after a donation went through
    uint256 public donationDos; // ... reverted with UsdcDrift or Unbacked: must stay 0
    uint256 public probeFailed; // ... reverted for any reason (logged)

    function _target(uint256 t, uint256 id) internal view returns (address) {
        if (t == T_MINTER) return address(m);
        if (t == T_CONVERTER) return r.converter();
        if (t == T_WALLET) return r.walletOf(creator);
        if (t == T_REDEEMER) return address(r);
        address dr = drops[id % 2];
        if (lastId[dr] == 0) return address(0);
        return r.payeeOf(dr, bound(id, 1, lastId[dr]));
    }

    /// Payee USDC, WETH and ETH are royalty by construction (the `royalty` action); a payee
    /// gets stock here only. ETH to the minter, converter and Redeemer must bounce.
    function donate(uint256 t, uint256 asset, uint256 i, uint256 amt, uint256 id) external {
        t = t % 5;
        asset = asset % 4;
        address to = _target(t, id);
        if (to == address(0)) return;
        if (t == T_PAYEE) asset = 1;
        if (asset == 0) {
            amt = bound(amt, 1, 1000e6);
            usdc.mint(to, amt);
            donatedUsdc[to] += amt;
        } else if (asset == 1) {
            address s = stocks[i % stocks.length];
            amt = bound(amt, 1, 1e10);
            MockB20(s).mint(to, amt);
            if (t == T_PAYEE) payeeStock[s] += amt;
            else donatedStock[s][to] += amt;
            if (t == T_WALLET) stockIn[s] += amt; // in custody, booked nowhere
        } else if (asset == 2) {
            amt = bound(amt, 1, 1 ether);
            vm.deal(address(this), address(this).balance + amt);
            (bool ok,) = to.call{value: amt}("");
            if (t == T_WALLET) {
                require(ok);
                unsweptEth += amt;
            } else if (ok) {
                ethAcceptedByRejecter++;
            }
        } else {
            amt = bound(amt, 1, 1 ether);
            vm.deal(address(this), address(this).balance + amt);
            weth.deposit{value: amt}();
            weth.transfer(to, amt);
            donatedWeth[to] += amt;
        }
        donations++;
        _probeMint(id);
    }

    /// The donation must not block the next mint (P15: the minter checks its in-call USDC
    /// difference; the Redeemer checks the wallet covers what it books).
    function _probeMint(uint256 seed) internal {
        address dr = drops[seed % 2];
        address h = actors[seed % 4];
        uint256 fee = m.MINT_FEE();
        uint256 pay = m.saleOf(dr).priceUsdc;
        vm.deal(h, h.balance + fee);
        usdc.mint(h, pay);
        vm.startPrank(h);
        usdc.approve(address(m), pay);
        uint256 first = m.minted(dr) + 1;
        Snap memory b = _snap(dr, first, 1, h);
        vm.recordLogs();
        try m.mintWithUsdc{value: fee}(dr, 1, h, _legs(dr)) returns (YolkoMinter.Minted memory x) {
            vm.stopPrank();
            _checkConservation(dr, 1, false, pay, fee, x, b, _snap(dr, first, 1, h));
            address[] memory st = r.stocksOf(dr);
            for (uint256 j; j < st.length; j++) {
                stockIn[st[j]] += x.stockIn[j];
            }
            lastId[dr] = x.firstTokenId;
            probeMints++;
        } catch (bytes memory err) {
            vm.stopPrank();
            bytes4 sel = bytes4(err);
            if (sel == YolkoMinter.UsdcDrift.selector || sel == Redeemer.Unbacked.selector) donationDos++;
            probeFailed++;
        }
    }

    /// Wallet ETH booked nowhere goes to the creator, exactly the donation (stock is never swept).
    function sweep() external {
        uint256 c0 = creator.balance;
        uint256 got = r.sweepUnattributed(creator);
        if (got != unsweptEth || creator.balance - c0 != got) sweepMismatch++;
        unsweptEth = 0;
    }

    /// P35: one stock's pool pays `bps` (0..10 %) less than the feed price.
    function skew(uint256 i, uint256 bps) external {
        bps = bound(bps, 0, 1000);
        uint256 px = uint256(feed.answer()) / 100; // raw USDC per whole stock
        MockCLPool p = MockCLPool(pools[i % pools.length]);
        if (p.token0() == address(usdc)) p.setPrice(1e8 * (10_000 - bps), px * 10_000);
        else p.setPrice(px * 10_000, 1e8 * (10_000 - bps));
    }

    /// P39: time passes without a feed update (the stale branch past 26 h).
    function ageFeed(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 0, 6 hours));
    }

    /// P12: the stock's pool stops (or resumes) trading.
    function toggleDown(uint256 i) external {
        MockCLPool p = MockCLPool(pools[i % pools.length]);
        p.setDown(!p.down());
    }

    /// Every stock pool (and the shared feed, so conversions stay in band) moves together.
    function movePrice(uint256 px) external {
        px = bound(px, 100e6, 300e6) + 1;
        for (uint256 i; i < pools.length; i++) {
            MockCLPool p = MockCLPool(pools[i]);
            if (p.token0() == address(usdc)) p.setPrice(1e8, px);
            else p.setPrice(px, 1e8);
        }
        feed.set(int256(px * 100), 1, block.timestamp);
    }

    function royalty(uint256 ds, uint256 id, uint256 amt, uint256 asset) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        address p = r.payeeOf(dr, bound(id, 1, lastId[dr]));
        asset = asset % 3;
        if (asset == 0) {
            amt = bound(amt, 1, 1 ether);
            vm.deal(address(this), amt);
            (bool ok,) = p.call{value: amt}("");
            require(ok);
        } else if (asset == 1) {
            amt = bound(amt, 1, 1 ether);
            vm.deal(address(this), amt);
            weth.deposit{value: amt}();
            weth.transfer(p, amt);
        } else {
            usdc.mint(p, bound(amt, 1, 1000e6));
        }
    }

    /// The keeper's route: the token's own stock pool (a down pool fails the leg, pending stays).
    function harvest(uint256 ds, uint256 id, bool convert) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        if (!convert) {
            r.harvest(dr, id);
            return;
        }
        address s = _tokenStock(dr, id);
        bool wasFallback = r.mintStockOf(dr, id) == 0 && r.pendingUsdc(dr, id) != 0 && !r.redeemed(dr, id);
        uint256 out = r.harvestAndConvert(dr, id, Redeemer.Route(ethPool, _poolOf(s), 0));
        stockIn[s] += out;
        if (wasFallback && out != 0) fallbackConverted++;
    }

    uint256 public convertFailed;

    /// Internal 8, guided: the first open fallback token from `id` on, its pool brought up,
    /// converted along its own stock (the payee may have no code yet).
    function convertFallback(uint256 ds, uint256 id) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        for (uint256 i; i < lastId[dr]; i++) {
            uint256 t = (id - 1 + i) % lastId[dr] + 1;
            if (r.redeemed(dr, t) || r.mintStockOf(dr, t) != 0 || r.pendingUsdc(dr, t) == 0) continue;
            address s = _tokenStock(dr, t);
            MockCLPool(_poolOf(s)).setDown(false);
            vm.recordLogs();
            uint256 out = r.harvestAndConvert(dr, t, Redeemer.Route(ethPool, _poolOf(s), 0));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 x; x < logs.length; x++) {
                if (logs[x].topics[0] == Redeemer.ConvertFailed.selector) convertFailed++;
            }
            stockIn[s] += out;
            if (out != 0) fallbackConverted++;
            return;
        }
    }

    function redeem(uint256 ds, uint256 id) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        address o;
        try I721(dr).ownerOf(id) returns (address x) {
            o = x;
        } catch {
            return;
        }
        if (o == address(r)) return;
        vm.prank(o);
        I721(dr).safeTransferFrom(o, address(r), id);
        burned[dr]++;
    }

    function burnStranded(uint256 ds, uint256 id) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        address o;
        try I721(dr).ownerOf(id) returns (address x) {
            o = x;
        } catch {
            return;
        }
        if (o == address(r)) return;
        vm.prank(o);
        I721(dr).transferFrom(o, address(r), id);
        r.burnStranded(dr, id);
        burned[dr]++;
    }

    /// A B20 blocks (or unblocks) one holder or the creator on one stock.
    function toggleBlock(uint256 i, uint256 a) external {
        MockB20 s = MockB20(stocks[i % stocks.length]);
        address who = actors[a % 5];
        s.setBlocked(who, !s.blocked(who));
    }

    function withdraw(uint256 ds, uint256 hs, uint256 i) external {
        address h = _h(hs);
        address s = stocks[i % stocks.length];
        if (MockB20(s).blocked(h)) return;
        vm.prank(h);
        r.withdrawStock(_d(ds), s);
    }

    function claim() external {
        address[] memory ds = new address[](2);
        (ds[0], ds[1]) = (drops[0], drops[1]);
        vm.recordLogs();
        r.claim(creator, ds);
        bytes32 sig = Redeemer.StockClaimDeferred.selector;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) claimDeferred++;
        }
    }

    /// D98 + P16: the admin names the token's own stock (must go through unless every id is
    /// closed), or a stock the token does not hold (must revert).
    function topUp(uint256 ds, uint256 id, uint256 amt, bool wrong) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        amt = bound(amt, 1, 1e10);
        address s = _tokenStock(dr, id);
        if (wrong) {
            address[] memory st = r.stocksOf(dr);
            s = st[(StockIndex.indexIn(st, s) + 1) % st.length];
            if (s == _tokenStock(dr, id)) return; // k = 1 never happens here
        }
        _fundAdmin(s, amt);
        uint256[] memory ids = new uint256[](1);
        uint256[] memory amts = new uint256[](1);
        (ids[0], amts[0]) = (id, amt);
        vm.prank(r.airdropAdmin());
        try r.topUp(dr, s, ids, amts) {
            if (wrong) wrongStockTopUpOk++;
            else topUpOk++;
        } catch {}
    }

    function topUpRange(uint256 ds, uint256 i, uint256 per) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        address[] memory st = r.stocksOf(dr);
        address s = st[i % st.length];
        per = bound(per, 1, 1e10);
        _fundAdmin(s, per * lastId[dr]);
        vm.prank(r.airdropAdmin());
        try r.topUpRange(dr, s, 1, lastId[dr], per) {
            topUpOk++;
        } catch {}
    }

    /// Stock minted to the admin counts as having entered (the admin is in the `out` set).
    function _fundAdmin(address s, uint256 amount) internal {
        address a = r.airdropAdmin();
        MockB20(s).mint(a, amount);
        stockIn[s] += amount;
        vm.prank(a);
        IERC20(s).approve(address(r), amount);
    }

    receive() external payable {}
}

library StockIndex {
    function indexIn(address[] memory st, address s) internal pure returns (uint256) {
        for (uint256 j; j < st.length; j++) {
            if (st[j] == s) return j;
        }
        revert("not in drop");
    }
}

contract MultiStockInvariantTest is Backed721Setup {
    uint256 constant N_STOCKS = 5;
    MultiStockHandler h;
    address dropA;
    address dropB;
    address[] allStocks;
    address[] allPools;

    function setUp() public {
        _setUpStack();
        allStocks.push(address(stock));
        allPools.push(address(stockPool));
        for (uint256 i = 1; i < N_STOCKS; i++) {
            MockB20 s = new MockB20();
            registry.setStock(address(s), _stockConfig());
            MockCLPool p = new MockCLPool(address(usdcT), address(s), 10, 1e8, uint256(STOCK_PRICE) / 100);
            cl1.register(p);
            s.mint(address(p), 1e14);
            allStocks.push(address(s));
            allPools.push(address(p));
        }
        dropA = _dropOf(0, 5);
        dropB = _dropOf(2, 3);
        h = new MultiStockHandler(
            redeemer, minter, usdcT, wethT, address(ethPool), stockFeed, creator, allStocks, allPools, [dropA, dropB]
        );
        targetContract(address(h));
    }

    function _dropOf(uint256 from, uint256 k) internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.stocks = new address[](k);
        for (uint256 j; j < k; j++) {
            p.stocks[j] = allStocks[from + j];
        }
        p.editionSize = 1000;
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    function _drops() internal view returns (address[2] memory) {
        return [dropA, dropB];
    }

    function _holders() internal view returns (address[] memory hs) {
        hs = new address[](5);
        for (uint256 i; i < 5; i++) {
            hs[i] = h.actors(i);
        }
    }

    /// A run in which no group ever fell back, or no fallback token was converted, proves
    /// nothing about P12/P13/Internal 8; the counts are logged.
    function afterInvariant() public view {
        console2.log(
            "d99_inv fallback_groups=%s credited_groups=%s fallback_converted=%s",
            h.fallbackGroups(),
            h.creditedGroups(),
            h.fallbackConverted()
        );
        console2.log(
            "d99_inv topup_ok=%s claim_deferred=%s convert_failed=%s", h.topUpOk(), h.claimDeferred(), h.convertFailed()
        );
        console2.log(
            "d99_inv floor_fallbacks=%s stale_s=%s", h.floorFallbacks(), block.timestamp - stockFeed.updatedAt()
        );
        console2.log(
            "f18_inv donations=%s probe_mints=%s probe_failed=%s", h.donations(), h.probeMints(), h.probeFailed()
        );
        console2.log("f18_inv qty=%s eth_mints=%s unswept_wei=%s", h.qtySum(), h.ethMints(), h.unsweptEth());
    }

    /// P35 (MM-1): no group is ever credited with less stock than its feed floor.
    function invariant_noCreditBelowFeedFloor() public view {
        assertEq(h.belowFloorCredited(), 0, "P35: credited below the feed floor");
    }

    /// Per stock: custody balance == booked == Σ ledger rows of both drops.
    // @matrix A-54
    function invariant_perStockCustodyEqualsBookedEqualsRows() public view {
        address w = redeemer.walletOf(creator);
        address[] memory hs = _holders();
        for (uint256 i; i < N_STOCKS; i++) {
            address s = allStocks[i];
            uint256 b = redeemer.booked(creator, s);
            // F1.8: stock donated to the wallet stays there, booked nowhere (never swept)
            assertEq(IERC20(s).balanceOf(w), b + h.donatedStock(s, w), "wallet == booked + donation");
            uint256 rows = _dropStockRows(dropA, s, h.lastId(dropA), hs) + _dropStockRows(dropB, s, h.lastId(dropB), hs);
            assertEq(rows, b, "booked == rows");
        }
    }

    /// Per drop and stock: Σ mintStockOf over that stock's open ids == mintBackingOutstanding;
    /// every token holds stocks[(id-1) % k]; a closed token keeps no mint stock or top-up; an
    /// open token of a priced drop is backed by stock or by pending USDC (P13), never by nothing.
    function invariant_perStockOutstandingAndTokenStock() public view {
        address[2] memory ds = _drops();
        for (uint256 d; d < 2; d++) {
            address[] memory st = redeemer.stocksOf(ds[d]);
            uint256 k = st.length;
            uint256[] memory sums = new uint256[](k);
            for (uint256 id = 1; id <= h.lastId(ds[d]); id++) {
                (address s,) = redeemer.backingOf(ds[d], id);
                assertEq(s, st[(id - 1) % k], "token stock == stocks[(id-1)%k]");
                uint256 v = redeemer.mintStockOf(ds[d], id);
                if (redeemer.redeemed(ds[d], id)) {
                    assertEq(v, 0, "closed token keeps no mint stock");
                    assertEq(redeemer.topUpStockOf(ds[d], id), 0, "closed token keeps no top-up");
                } else {
                    assertTrue(
                        v != 0 || redeemer.pendingUsdc(ds[d], id) != 0 || redeemer.royaltyStock(ds[d], id) != 0,
                        "open token backed by stock or pending USDC"
                    );
                }
                sums[(id - 1) % k] += v;
            }
            for (uint256 j; j < k; j++) {
                assertEq(sums[j], redeemer.mintBackingOutstanding(ds[d], st[j]), "sum == outstanding");
            }
        }
    }

    /// Per stock: everything that came in sits in the wallet or went out to a holder, the
    /// creator or the admin. The Redeemer, YolkoMinter and the converter hold none.
    function invariant_perStockConservation() public view {
        address w = redeemer.walletOf(creator);
        address admin = redeemer.airdropAdmin();
        address conv = redeemer.converter();
        for (uint256 i; i < N_STOCKS; i++) {
            IERC20 s = IERC20(allStocks[i]);
            uint256 out = s.balanceOf(admin) + s.balanceOf(creator);
            for (uint256 a; a < 4; a++) {
                out += s.balanceOf(h.actors(a));
            }
            assertEq(s.balanceOf(w) + out, h.stockIn(address(s)), "conservation");
            // F1.8: a donation to these stays exactly as donated (no path takes or adds to it)
            address r_ = address(redeemer);
            assertEq(s.balanceOf(r_), h.donatedStock(address(s), r_), "redeemer keeps only a donation");
            assertEq(s.balanceOf(address(minter)), h.donatedStock(address(s), address(minter)), "minter stock");
            assertEq(s.balanceOf(conv), h.donatedStock(address(s), conv), "converter stock");
        }
    }

    /// F1.8: stock donated to a payee stays there (harvest and redeem move ETH/WETH/USDC only).
    // @matrix C-10 J-11
    function invariant_payeeStockStays() public view {
        uint256[N_STOCKS] memory sums;
        address[2] memory ds = _drops();
        for (uint256 d; d < 2; d++) {
            for (uint256 id = 1; id <= h.lastId(ds[d]); id++) {
                address p = redeemer.payeeOf(ds[d], id);
                for (uint256 i; i < N_STOCKS; i++) {
                    sums[i] += IERC20(allStocks[i]).balanceOf(p);
                }
            }
        }
        for (uint256 i; i < N_STOCKS; i++) {
            assertEq(sums[i], h.payeeStock(allStocks[i]), "payee stock == donation");
        }
    }

    /// P15 and P24: YolkoMinter and the converter end every call with no USDC, WETH or ETH
    /// of their own (F1.8: a straight USDC/WETH donation stays put, ETH bounces); no
    /// allowance from the minter to the Redeemer survives a mint.
    // @matrix A-25 J-11
    function invariant_minterAndConverterHoldNothing() public view {
        address conv = redeemer.converter();
        assertEq(usdcT.balanceOf(address(minter)), h.donatedUsdc(address(minter)), "minter USDC");
        assertEq(wethT.balanceOf(address(minter)), h.donatedWeth(address(minter)), "minter WETH");
        assertEq(address(minter).balance, 0, "minter ETH");
        assertEq(usdcT.allowance(address(minter), address(redeemer)), 0, "minter allowance");
        assertEq(usdcT.balanceOf(conv), h.donatedUsdc(conv), "converter USDC");
        assertEq(wethT.balanceOf(conv), h.donatedWeth(conv), "converter WETH");
        assertEq(conv.balance, 0, "converter ETH");
    }

    /// F1.8 (a) D92: the Treasury's ProtocolRewards balance == Σ StockMinted.fee == MINT_FEE × Σ qty.
    // @matrix A-27 C-05
    function invariant_treasuryFeeConservation() public view {
        assertEq(IPRBalance(pr).balanceOf(treasury), h.feeSum(), "Treasury == sum of StockMinted.fee");
        assertEq(h.feeSum(), minter.MINT_FEE() * h.qtySum(), "fee == MINT_FEE x qty");
    }

    /// F1.8 (b): every mint's price split into pools + creator share + backing share, exactly.
    // @matrix A-27
    function invariant_mintPriceConservation() public view {
        assertEq(h.mintConservationBreaks(), 0, "mint price split");
    }

    /// F1.8 (c) Premise 15: donations never block a mint, ETH never lands where it cannot be
    /// accounted, and sweepUnattributed pays the wallet's ETH donation and nothing else.
    // @matrix A-25 A-50 B-25 C-10 J-11
    function invariant_donationsHarmless() public view {
        assertEq(h.donationDos(), 0, "donation blocked a mint (UsdcDrift/Unbacked)");
        assertEq(h.ethAcceptedByRejecter(), 0, "minter/converter/Redeemer took plain ETH");
        assertEq(h.sweepMismatch(), 0, "sweepUnattributed paid other than the donation");
        address w = redeemer.walletOf(creator);
        assertEq(usdcT.balanceOf(w), h.donatedUsdc(w), "wallet USDC == donation");
        assertEq(wethT.balanceOf(w), h.donatedWeth(w), "wallet WETH == donation");
    }

    /// ETH and USDC books: the Redeemer holds exactly what it owes; each payee holds at least
    /// its pending backing, so per drop Σ pendingUsdc <= Σ payee USDC (P13).
    // @matrix A-50
    function invariant_ethAndUsdcBooks() public view {
        uint256 cl;
        uint256 clU;
        for (uint256 i; i < 5; i++) {
            cl += redeemer.claimable(h.actors(i));
            clU += redeemer.claimableUsdc(h.actors(i));
        }
        assertEq(address(redeemer).balance, redeemer.feeOwed() + cl, "redeemer ETH");
        assertEq(redeemer.walletOf(creator).balance, redeemer.accruedTotal(creator) + h.unsweptEth(), "wallet ETH");
        uint256 accU = redeemer.accruedUsdc(dropA) + redeemer.accruedUsdc(dropB);
        uint256 donU = h.donatedUsdc(address(redeemer));
        assertEq(usdcT.balanceOf(address(redeemer)), redeemer.feeOwedUsdc() + clU + accU + donU, "redeemer USDC");
        address[2] memory ds = _drops();
        for (uint256 d; d < 2; d++) {
            uint256 pend;
            uint256 held;
            for (uint256 id = 1; id <= h.lastId(ds[d]); id++) {
                address p = redeemer.payeeOf(ds[d], id);
                uint256 pu = redeemer.pendingUsdc(ds[d], id);
                assertGe(p.balance, redeemer.pendingEth(ds[d], id), "payee ETH >= pending");
                assertGe(usdcT.balanceOf(p), pu, "payee USDC >= pending");
                pend += pu;
                held += usdcT.balanceOf(p);
            }
            assertLe(pend, held, "sum pendingUsdc <= sum payee USDC");
        }
    }

    function invariant_noWrongStockTopUp() public view {
        assertEq(h.wrongStockTopUpOk(), 0, "P16: top-up in a stock the token does not hold");
    }

    /// minted == live + burned, in YolkoMinter, the drop and the Redeemer.
    function invariant_mintedEqualsLivePlusBurned() public view {
        address[2] memory ds = _drops();
        for (uint256 d; d < 2; d++) {
            assertEq(I721(ds[d]).totalMinted(), minter.minted(ds[d]), "drop counter == YolkoMinter");
            assertEq(redeemer.collectionOf(ds[d]).minted, minter.minted(ds[d]));
            assertEq(redeemer.collectionOf(ds[d]).closed, h.burned(ds[d]));
        }
    }
}
