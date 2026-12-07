// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockWETH, MockUSDC} from "../utils/MockTokens.sol";
import {MockCLPool, MockFeed} from "../utils/MockCL.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";

/// Random walks over the D69/D70 money paths (plan Activation Proof 6, Pre-Mortem 1/3):
/// mint by USDC / ETH at a moving pool price (D70: per-token backing, qty 1..7 so
/// stockIn % qty != 0 happens), royalty in ETH / WETH / USDC, harvest, conversion,
/// redeem (pushed or deferred by a block), holder burn attempt (D91: must fail), stranded burn,
/// claim, R3 flushes (P32: royalty R3 only, no mint R3). Two creators, one drop each, same stock.
contract StockHandler is Test {
    Redeemer immutable r;
    YolkoMinter immutable m;
    MockB20 immutable stock;
    MockUSDC immutable usdc;
    MockWETH immutable weth;
    address immutable ethPool;
    address immutable stockPool;
    MockFeed immutable feed;
    address[2] public drops;
    address[2] public creators;
    address[4] public holders;

    uint256 public stockIn; // stock that entered custody (mint + conversion)
    uint256 public stockToCreators;
    mapping(address => uint256) public burned;
    /// D91 (F31/R-8 gone): a holder's own burn that went through. Must stay 0.
    uint256 public holderBurns;
    mapping(address => uint256) public lastId;
    uint256 public topUpOk; // D98: top-ups that went through

    constructor(
        Redeemer r_,
        YolkoMinter m_,
        MockB20 s_,
        MockUSDC u_,
        MockWETH w_,
        address ep,
        address sp,
        address[2] memory ds,
        address[2] memory cs,
        MockFeed f
    ) {
        (r, m, stock, usdc, weth, ethPool, stockPool) = (r_, m_, s_, u_, w_, ep, sp);
        feed = f;
        drops = ds;
        creators = cs;
        for (uint256 i; i < 4; i++) {
            holders[i] = makeAddr(string.concat("h", vm.toString(i)));
        }
    }

    function _d(uint256 seed) internal view returns (address) {
        return drops[seed % 2];
    }

    function _h(uint256 seed) internal view returns (address) {
        return holders[seed % 4];
    }

    /// D99 P8: the single-stock drops' one leg, no floor of its own.
    function _legs() internal view returns (YolkoMinter.Legs memory l) {
        l.pools = new address[](1);
        l.pools[0] = stockPool;
        l.minStockOutPerToken = new uint256[](1);
    }

    function mint(uint256 ds, uint256 hs, uint256 q, uint256 how) external {
        address dr = _d(ds);
        address h = _h(hs);
        q = bound(q, 1, 7);
        uint256 fee = m.MINT_FEE() * q;
        vm.deal(h, h.balance + fee + 1 ether);
        vm.startPrank(h);
        YolkoMinter.Minted memory x;
        if (how % 2 == 0) {
            uint256 pay = uint256(m.saleOf(dr).priceUsdc) * q;
            usdc.mint(h, pay);
            usdc.approve(address(m), pay);
            x = m.mintWithUsdc{value: fee}(dr, q, h, _legs());
        } else {
            x = m.mintWithEth{value: fee + 1 ether}(dr, q, h, ethPool, _legs());
        }
        vm.stopPrank();
        stockIn += x.stockIn[0];
        lastId[dr] = x.firstTokenId + q - 1;
        _markFallback(dr, x, q);
    }

    function _markFallback(address dr, YolkoMinter.Minted memory x, uint256 q) internal {
        if (x.fallbackMask == 0) return;
        fallbackMints++;
        for (uint256 i; i < q; i++) {
            fellBack[dr][x.firstTokenId + i] = true;
        }
    }

    /// D70: the stock pool (and its feed, so conversions stay in band) moves to 100..300
    /// USDC per stock, with an odd raw ratio so per-token amounts do not divide evenly.
    function movePrice(uint256 px) external {
        px = bound(px, 100e6, 300e6) + 1;
        if (MockCLPool(stockPool).token0() == address(usdc)) MockCLPool(stockPool).setPrice(1e8, px);
        else MockCLPool(stockPool).setPrice(px, 1e8);
        feed.set(int256(px * 100), 1, block.timestamp);
    }

    function royalty(uint256 ds, uint256 id, uint256 amt, uint256 asset) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        address p = r.payeeOf(dr, id);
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
            amt = bound(amt, 1, 1000e6);
            usdc.mint(p, amt);
        }
    }

    function harvest(uint256 ds, uint256 id, bool convert) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        if (convert) {
            uint256 out = r.harvestAndConvert(dr, id, Redeemer.Route(ethPool, stockPool, 0));
            stockIn += out;
        } else {
            r.harvest(dr, id);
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

    function burnDirect(uint256 ds, uint256 id, bool strand) external {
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
        if (strand) {
            vm.prank(o);
            I721(dr).transferFrom(o, address(r), id);
            r.burnStranded(dr, id);
            burned[dr]++;
        } else {
            vm.prank(o);
            try I721(dr).burn(id) {
                holderBurns++;
            } catch {}
        }
    }

    /// FR-1: a payee (or a holder) on the USDC blacklist, then off it again.
    function toggleUsdcBlacklist(uint256 ds, uint256 id, bool payee) external {
        address a;
        if (payee) {
            address dr = _d(ds);
            if (lastId[dr] == 0) return;
            a = r.payeeOf(dr, bound(id, 1, lastId[dr]));
        } else {
            a = _h(id);
        }
        usdc.blacklist(a, !usdc.blacklisted(a));
    }

    uint256 public stuckSeen;
    uint256 public unsplitSeen; // CR-17: the guided path actually ran

    /// FR-1, guided: harvest USDC royalty, blacklist the payee, then redeem (left blacklisted;
    /// toggleUsdcBlacklist / releaseStuck clear it later).
    function redeemBlockedPayee(uint256 ds, uint256 id, uint256 amt) external {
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
        address p = r.payeeOf(dr, id);
        if (usdc.blacklisted(p)) return;
        usdc.mint(p, bound(amt, 1e6, 1000e6));
        r.harvest(dr, id);
        usdc.blacklist(p, true);
        vm.prank(o);
        I721(dr).safeTransferFrom(o, address(r), id);
        burned[dr]++;
        if (r.stuckUsdcTo(dr, id) != address(0)) stuckSeen++;
    }

    /// CR-17, guided: USDC royalty never harvested, payee blacklisted, then redeem: the
    /// unsplit live part must keep its owner and its live split.
    function redeemBlockedUnsplit(uint256 ds, uint256 id, uint256 amt) external {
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
        address p = r.payeeOf(dr, id);
        if (usdc.blacklisted(p)) return;
        usdc.mint(p, bound(amt, 1e6, 1000e6));
        usdc.blacklist(p, true);
        vm.prank(o);
        I721(dr).safeTransferFrom(o, address(r), id);
        burned[dr]++;
        if (r.unsplitLiveUsdc(dr, id) != 0) unsplitSeen++;
    }

    function releaseStuck(uint256 ds, uint256 id) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        id = bound(id, 1, lastId[dr]);
        try r.releaseStuckUsdc(dr, id) {} catch {}
    }

    function toggleBlock(uint256 hs) external {
        address h = _h(hs);
        stock.setBlocked(h, !stock.blocked(h));
    }

    function withdraw(uint256 ds, uint256 hs) external {
        address h = _h(hs);
        if (stock.blocked(h)) return;
        vm.prank(h);
        r.withdrawStock(_d(ds), address(stock));
    }

    function claim(uint256 cs) external {
        address c = creators[cs % 2];
        address[] memory ds = new address[](1);
        ds[0] = drops[cs % 2];
        uint256 b = stock.balanceOf(c);
        r.claim(c, ds);
        stockToCreators += stock.balanceOf(c) - b;
    }

    function flush() external {
        r.flushFee(); // P32: no mint R3, so no stock fee to flush
    }

    /// D98: the admin (feeSink) tops up a range that may hold redeemed or stranded-then-burned
    /// tokens; an all-closed range reverts (NothingToTopUp) and leaves the stock with the admin.
    function topUpRange(uint256 ds, uint256 from, uint256 len, uint256 per) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        from = bound(from, 1, lastId[dr]);
        uint256 to = bound(from + len, from, lastId[dr]);
        per = bound(per, 1, 1e10);
        _fundAdmin(per * (to - from + 1));
        vm.prank(r.feeSink());
        try r.topUpRange(dr, address(stock), from, to, per) {
            topUpOk++;
        } catch {}
    }

    /// D98: a list with a repeated id (amounts sum) and independent amounts.
    function topUpList(uint256 ds, uint256 a, uint256 b, uint256 amt) external {
        address dr = _d(ds);
        if (lastId[dr] == 0) return;
        uint256[] memory ids = new uint256[](3);
        uint256[] memory amts = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (bound(a, 1, lastId[dr]), bound(b, 1, lastId[dr]), bound(a, 1, lastId[dr]));
        amt = bound(amt, 1, 1e10);
        (amts[0], amts[1], amts[2]) = (amt, amt / 2 + 1, 3);
        _fundAdmin(amts[0] + amts[1] + amts[2]);
        vm.prank(r.feeSink());
        try r.topUp(dr, address(stock), ids, amts) {
            topUpOk++;
        } catch {}
    }

    // ------------------------------------------------------------ F1.4: market states (S48 A-22/A-24/A-34/A-60, E-01/E-05/E-07)

    YolkoRegistry public reg;
    MockFeed public seq;
    uint256 public stressMints; // mints that went through under a non-normal state
    uint256 public stressMintReverts; // must stay 0: no market state locks a mint
    uint256 public fallbackMints;
    mapping(address => mapping(uint256 => bool)) public fellBack; // P12: the token's mint waits as USDC
    uint256 public mode; // 0 normal, 1 stale stock feed, 2 sequencer down, 3 sequencer grace, 4 registry brake

    /// Once, from setUp (the fuzzer calls it too; later calls are no-ops).
    function setEnv(YolkoRegistry reg_, MockFeed seq_) external {
        if (address(reg) != address(0)) return;
        (reg, seq) = (reg_, seq_);
    }

    uint256 public setupReverts; // must stay 0: the state change itself never fails

    /// Moves the market into one state, then mints once through it (USDC path, payer = this).
    /// Run as a self-call so a failed setup is counted instead of discarded by the fuzzer.
    function market(uint256 mode_, uint256 ds, uint256 hs, uint256 q) external {
        try this.marketInner(mode_, ds, hs, q) {}
        catch {
            setupReverts++;
        }
    }

    function marketInner(uint256 mode_, uint256 ds, uint256 hs, uint256 q) external {
        if (msg.sender != address(this)) return; // not a fuzz target of its own
        mode = mode_ % 5;
        (int256 px,,) = _feedNow();
        feed.set(px, 1, mode == 1 ? block.timestamp - 27 hours : block.timestamp);
        if (mode == 2) seq.set(1, block.timestamp - 1 hours, block.timestamp);
        else if (mode == 3) seq.set(0, block.timestamp - 10 minutes, block.timestamp);
        else seq.set(0, 1, block.timestamp);
        reg.setStock(
            address(stock), YolkoRegistry.StockConfig(mode != 4, 1, 100, type(uint128).max, mode == 4 ? address(0) : address(feed))
        );
        address dr = _d(ds);
        q = bound(q, 1, 3);
        uint256 pay = uint256(m.saleOf(dr).priceUsdc) * q;
        usdc.mint(address(this), pay);
        usdc.approve(address(m), pay);
        uint256 fee = m.MINT_FEE() * q;
        vm.deal(address(this), address(this).balance + fee);
        try m.mintWithUsdc{value: fee}(dr, q, _h(hs), _legs()) returns (YolkoMinter.Minted memory x) {
            stockIn += x.stockIn[0];
            lastId[dr] = x.firstTokenId + q - 1;
            if (mode != 0) stressMints++;
            _markFallback(dr, x, q);
        } catch {
            stressMintReverts++;
        }
    }

    function _feedNow() internal view returns (int256 a, uint256 s, uint256 u) {
        (, a, s, u,) = feed.latestRoundData();
    }

    /// Stock minted to the admin counts as having entered (the admin is feeSink, in `out`).
    function _fundAdmin(uint256 amount) internal {
        address a = r.feeSink();
        stock.mint(a, amount);
        stockIn += amount;
        vm.prank(a);
        stock.approve(address(r), amount);
    }

    receive() external payable {}
}

contract StockBackedInvariantTest is Backed721Setup {
    StockHandler h;
    address creator2 = makeAddr("creator-2");
    address drop2;

    function setUp() public {
        _setUpStack();
        drop2 = _newDrop(creator2);
        h = new StockHandler(
            redeemer,
            minter,
            stock,
            usdcT,
            wethT,
            address(ethPool),
            address(stockPool),
            [drop, drop2],
            [creator, creator2],
            stockFeed
        );
        h.setEnv(registry, sequencer);
        registry.transferOwnership(address(h)); // the handler plays the registry owner (brake)
        vm.prank(address(h));
        registry.acceptOwnership();
        targetContract(address(h));
    }

    function _holders() internal view returns (address[] memory hs) {
        hs = new address[](4);
        for (uint256 i; i < 4; i++) {
            hs[i] = h.holders(i);
        }
    }

    /// D98: a run whose top-ups all reverted would prove nothing about them; the count is logged.
    function afterInvariant() public view {
        console2.log("d98_topup_ok count=%s", h.topUpOk());
        console2.log("f14_market stress_mints=%s fallback_mints=%s", h.stressMints(), h.fallbackMints());
    }

    // @matrix A-22 A-24 A-34 A-60 B-61 B-63 B-69 E-01 E-05 E-07
    /// No market state (stale feed, sequencer down or in grace, registry brake) locks a
    /// mint; it credits stock or falls back to USDC. The money invariants below hold
    /// across these states, convert failures included.
    function invariant_marketStateNeverLocksMint() public view {
        assertEq(h.stressMintReverts(), 0, "a market state locked a mint");
        assertEq(h.setupReverts(), 0, "market setup failed");
    }

    /// Per creator: custody balance == booked == Σ ledger rows (no donations here).
    function invariant_custodyEqualsBookedEqualsRows() public view {
        address[2] memory cs = [creator, creator2];
        address[2] memory ds = [drop, drop2];
        for (uint256 i; i < 2; i++) {
            uint256 b = redeemer.booked(cs[i], address(stock));
            assertEq(stock.balanceOf(redeemer.walletOf(cs[i])), b, "wallet == booked");
            assertEq(_dropStockRows(ds[i], h.lastId(ds[i]), _holders()), b, "booked == rows");
        }
    }

    /// D70 Pre-Mortem 1: Σ mintStockOf over live tokens == mintBackingOutstanding, and a
    /// closed token keeps no mint stock.
    function invariant_mintStockSumsToOutstanding() public view {
        address[2] memory ds = [drop, drop2];
        for (uint256 i; i < 2; i++) {
            uint256 s;
            for (uint256 id = 1; id <= h.lastId(ds[i]); id++) {
                uint256 v = redeemer.mintStockOf(ds[i], id);
                if (redeemer.redeemed(ds[i], id) || h.fellBack(ds[i], id)) {
                    assertEq(v, 0, "closed or fallen-back token keeps no mint stock");
                } else {
                    assertGt(v, 0, "live token has mint stock");
                }
                s += v;
            }
            assertEq(s, redeemer.mintBackingOutstanding(ds[i], address(stock)), "sum == outstanding");
            for (uint256 id = 1; id <= h.lastId(ds[i]); id++) {
                if (redeemer.redeemed(ds[i], id)) assertEq(redeemer.topUpStockOf(ds[i], id), 0, "D98: closed token keeps no top-up");
            }
            assertEq(redeemer.mintStockOf(ds[i], h.lastId(ds[i]) + 1), 0, "no row past the last id");
        }
    }

    /// minted == live + burned, in YolkoMinter, the drop and the Redeemer.
    function invariant_mintedEqualsLivePlusBurned() public view {
        address[2] memory ds = [drop, drop2];
        for (uint256 i; i < 2; i++) {
            uint256 live;
            for (uint256 id = 1; id <= h.lastId(ds[i]); id++) {
                try I721(ds[i]).ownerOf(id) returns (address) {
                    live++;
                } catch {}
            }
            assertEq(I721(ds[i]).totalMinted(), minter.minted(ds[i]), "drop counter == YolkoMinter");
            assertEq(minter.minted(ds[i]), live + h.burned(ds[i]));
            assertEq(redeemer.collectionOf(ds[i]).minted, minter.minted(ds[i]));
            assertEq(redeemer.collectionOf(ds[i]).closed, h.burned(ds[i]));
        }
    }

    /// D91: a burn and the close of its token happen in one transaction (only the Redeemer
    /// burns), so every burned token is redeemed; and no holder burn ever went through.
    function invariant_burnedImpliesRedeemed() public view {
        assertEq(h.holderBurns(), 0, "F31: holder burned");
        address[2] memory ds = [drop, drop2];
        for (uint256 i; i < 2; i++) {
            for (uint256 id = 1; id <= h.lastId(ds[i]); id++) {
                try I721(ds[i]).ownerOf(id) returns (address) {}
                catch {
                    assertTrue(redeemer.redeemed(ds[i], id), "burned but not redeemed");
                }
            }
        }
    }

    /// Stock conservation: everything that came in is in a wallet, with a holder, the
    /// creators or feeSink. Nothing stays in the Redeemer or the YolkoMinter.
    function invariant_stockConservation() public view {
        uint256 out = stock.balanceOf(feeSink) + stock.balanceOf(creator) + stock.balanceOf(creator2);
        for (uint256 i; i < 4; i++) {
            out += stock.balanceOf(h.holders(i));
        }
        uint256 custody = stock.balanceOf(redeemer.walletOf(creator)) + stock.balanceOf(redeemer.walletOf(creator2));
        assertEq(custody + out, h.stockIn(), "conservation");
        assertEq(stock.balanceOf(address(redeemer)), 0);
        assertEq(stock.balanceOf(address(minter)), 0);
    }

    /// ETH: the Redeemer holds exactly R3 owed + failed pushes; wallets their creator's share;
    /// payees at least their pending backing. USDC likewise.
    function invariant_ethAndUsdcLedgers() public view {
        uint256 cl;
        uint256 clU;
        for (uint256 i; i < 4; i++) {
            cl += redeemer.claimable(h.holders(i));
            clU += redeemer.claimableUsdc(h.holders(i));
        }
        cl += redeemer.claimable(creator) + redeemer.claimable(creator2);
        clU += redeemer.claimableUsdc(creator) + redeemer.claimableUsdc(creator2);
        assertEq(address(redeemer).balance, redeemer.feeOwed() + cl, "redeemer ETH");
        assertEq(redeemer.walletOf(creator).balance, redeemer.accruedTotal(creator), "wallet ETH 1");
        assertEq(redeemer.walletOf(creator2).balance, redeemer.accruedTotal(creator2), "wallet ETH 2");
        uint256 accU = redeemer.accruedUsdc(drop) + redeemer.accruedUsdc(drop2);
        assertEq(usdcT.balanceOf(address(redeemer)), redeemer.feeOwedUsdc() + clU + accU, "redeemer USDC");
        address[2] memory ds = [drop, drop2];
        for (uint256 k; k < 2; k++) {
            for (uint256 id = 1; id <= h.lastId(ds[k]); id++) {
                address p = redeemer.payeeOf(ds[k], id);
                assertGe(p.balance, redeemer.pendingEth(ds[k], id), "payee ETH >= pending");
                assertGe(usdcT.balanceOf(p), redeemer.pendingUsdc(ds[k], id), "payee USDC >= pending");
            }
        }
        assertEq(address(minter).balance, 0, "minter keeps no ETH");
        // FR-1: a closed token's USDC still on its payee always has someone it is owed to.
        for (uint256 k; k < 2; k++) {
            for (uint256 id = 1; id <= h.lastId(ds[k]); id++) {
                if (redeemer.redeemed(ds[k], id) && redeemer.pendingUsdc(ds[k], id) != 0) {
                    assertTrue(redeemer.stuckUsdcTo(ds[k], id) != address(0), "FR-1: closed pending USDC has an owner");
                }
                uint256 un = redeemer.unsplitLiveUsdc(ds[k], id);
                if (un != 0) {
                    assertTrue(redeemer.redeemed(ds[k], id), "CR-17: unsplit only on closed tokens");
                    assertTrue(redeemer.stuckUsdcTo(ds[k], id) != address(0), "CR-17: unsplit USDC has an owner");
                    assertGe(usdcT.balanceOf(redeemer.payeeOf(ds[k], id)), redeemer.pendingUsdc(ds[k], id) + un, "CR-17: payee holds pending + unsplit");
                }
            }
        }
        assertEq(usdcT.balanceOf(address(minter)), 0);
        assertEq(wethT.balanceOf(address(minter)), 0);
    }
}
