// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DropController} from "../../src/DropController.sol";

/// Test sprint F1.6 (S48 I family): every numeric parameter at its bound and one past it,
/// and where integer rounding leaves its remainder (S48 I notes 1: per = got / n and the
/// `each` floor leave it to the creator; `_defer`'s `each` floor leaves it to accruedUsdc).
/// No step creates value: the parts always sum to what was paid or swapped.
contract BoundariesTest is Backed721Setup {
    address alice = makeAddr("alice");

    function setUp() public {
        _setUpStack();
    }

    // ------------------------------------------------------------ create bounds (D79)

    // @matrix C-07 I-04
    /// Supply 1 and 1.000, duration 60 s (D103: MIN_DURATION) and 30 days are accepted; 0,
    /// 1.001, 59 s and 30 days + 1 s revert with the value. The accepted drops carry the bound.
    function test_I_createBounds_supplyAndDuration() public {
        DropController.DropParams memory p = _params();
        p.editionSize = 1;
        p.duration = 60;
        address a = _create(p);
        assertEq(I721(a).totalMinted(), 0);
        YolkoMinter.Sale memory s = minter.saleOf(a);
        assertEq(s.end, block.timestamp + 60, "60 s window (start 0 = opened at create)");

        p = _params();
        p.editionSize = controller.MAX_SUPPLY();
        p.duration = controller.MAX_DURATION();
        s = minter.saleOf(_create(p));
        assertEq(s.end, block.timestamp + 30 days, "30 day window");

        p = _params();
        p.editionSize = controller.MAX_SUPPLY() + 1;
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(DropController.BadSupply.selector, uint64(1001)));
        controller.createDrop(p);
        p = _params();
        p.duration = controller.MAX_DURATION() + 1;
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(DropController.BadDuration.selector, uint32(30 days + 1)));
        controller.createDrop(p);
        p = _params();
        p.duration = 59;
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(DropController.BadDuration.selector, uint32(59)));
        controller.createDrop(p);
    }

    // @matrix C-07
    /// A supply-1 drop sells exactly one token; the second mint is sold out.
    function test_I_supplyOne_soldOutAfterOne() public {
        DropController.DropParams memory p = _params();
        p.editionSize = 1;
        address a = _create(p);
        assertEq(_mint(a, alice, 1), 1);
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, REWARD);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        vm.expectRevert(); // YolkoDrop sold out (selector pinned in YolkoDrop.t.sol)
        minter.mintWithUsdc{value: REWARD}(a, 1, alice, _legs());
        vm.stopPrank();
        assertEq(I721(a).totalMinted(), 1);
    }

    // @matrix I-12
    /// royaltyBackingBps 0 and 10.000 are accepted, 10.001 is BadRate (RD:257); backingBps
    /// at 0 and 10.000 too (10.001 is pinned in RedeemerStock.t.sol).
    function test_I_rateBounds_royaltyAndMintBacking() public {
        uint16[2] memory ok = [uint16(0), uint16(10_000)];
        for (uint256 i; i < 2; i++) {
            DropController.DropParams memory p = _params();
            p.royaltyBackingBps = ok[i];
            p.backingBps = ok[i];
            Redeemer.Collection memory c = redeemer.collectionOf(_create(p));
            assertEq(c.royaltyBackingBps, ok[i]);
            assertEq(c.backingBps, ok[i]);
        }
        DropController.DropParams memory q = _params();
        q.royaltyBackingBps = 10_001;
        vm.prank(creator);
        vm.expectRevert(Redeemer.BadRate.selector);
        controller.createDrop(q);
    }

    // ------------------------------------------------------------ window seconds (E-20, I-04)

    // @matrix E-20 I-04
    /// The window is [start, end): `start` and `end − 1` mint, `end` is SaleClosed.
    function test_I_window_startInclusive_endExclusive() public {
        uint64 start = uint64(block.timestamp) + 100;
        DropController.DropParams memory p = _params();
        p.saleStart = start;
        p.duration = 60;
        address a = _create(p);
        vm.warp(start - 1);
        _expectClosed(a, start, start + 60);
        vm.warp(start);
        _mint(a, alice, 1);
        vm.warp(start + 59);
        _mint(a, alice, 1);
        vm.warp(start + 60);
        _expectClosed(a, start, start + 60);
        assertEq(I721(a).totalMinted(), 2);
    }

    // @matrix E-20 I-04
    /// D103 (F1.6 finding): a 1 s window opened only in the create block, or in no block when
    /// a scheduled start fell off Base's 2 s grid. The minimum is now MIN_DURATION = 60 s, so
    /// every window spans ~30 blocks whatever its offset: 1 and 59 s revert, and a 60 s window
    /// starting off the grid mints in its first and last 2 s block.
    function test_D103_minDuration_everyWindowHasBlocks() public {
        assertEq(controller.MIN_DURATION(), 60);
        uint256 t = vm.getBlockTimestamp(); // via-IR re-reads block.timestamp after a warp
        DropController.DropParams memory p = _params();
        p.duration = 1;
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(DropController.BadDuration.selector, uint32(1)));
        controller.createDrop(p);

        p.duration = 60;
        p.saleStart = uint64(t + 3); // off the even grid t, t+2, t+4 …
        address off = _create(p);
        vm.warp(t + 2);
        _expectClosed(off, uint64(t + 3), uint64(t + 63));
        vm.warp(t + 4); // first block inside
        _mint(off, alice, 1);
        vm.warp(t + 62); // last block inside
        _mint(off, alice, 1);
        vm.warp(t + 64);
        _expectClosed(off, uint64(t + 3), uint64(t + 63));
        assertEq(I721(off).totalMinted(), 2);
    }

    // ------------------------------------------------------------ price and floor (I-24, I-33)

    // @matrix I-24
    /// priceUsdc = 1 (one raw USDC): the leg buys < 1 raw stock per token, below the P27
    /// floor of 1, so the group falls back; each = 1 × bps / 1e4 = 0, so nothing waits on
    /// the payees and the whole payment joins accruedUsdc. Paid = accrued, nothing created.
    function test_I_priceOneRaw_fallsBack_allToAccrued() public {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 1;
        address a = _create(p);
        uint256 rd0 = usdcT.balanceOf(address(redeemer));
        YolkoMinter.Minted memory r = _mintR(a, alice, 3);
        assertEq(r.fallbackMask, 1, "P27 fallback");
        assertEq(r.stockIn[0], 0);
        for (uint256 id = 1; id <= 3; id++) {
            assertEq(redeemer.mintStockOf(a, id), 0);
            assertEq(redeemer.pendingUsdc(a, id), 0, "each floors to 0");
            assertEq(usdcT.balanceOf(redeemer.payeeOf(a, id)), 0);
        }
        assertEq(redeemer.accruedUsdc(a), 3, "all 3 raw USDC accrued");
        assertEq(usdcT.balanceOf(address(redeemer)) - rd0, 3);
        assertEq(usdcT.balanceOf(address(minter)), 0, "P15");
    }

    // @matrix I-33
    /// Registry maxSlippageBps = 0: the fresh-feed floor is the full feed price. A pool at
    /// exactly the feed price credits (floor reached, `>=`); 1 bps worse falls back, where
    /// the default 100 bps still credits.
    function test_I_zeroSlippage_floorIsFeedPrice() public {
        registry.setStock(address(stock), YolkoRegistry.StockConfig(true, 1, 0, type(uint128).max, address(stockFeed)));
        StockConverter cv = StockConverter(minter.converter());
        assertEq(cv.stockFloor(address(stock), PRICE_USDC), MINT_STOCK, "floor = feed price");
        YolkoMinter.Minted memory r = _mintR(drop, alice, 1);
        assertEq(r.fallbackMask, 0);
        assertEq(r.stockIn[0], MINT_STOCK);

        _setStockPrice(99_990_000, 150e6); // 1 bps below the feed
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        r = _mintR(drop, alice, 1);
        assertEq(r.fallbackMask, 1, "1 bps falls back at 0 slippage");
        _assertMintDeferred(drop, 2, 1, accrued0);

        registry.setStock(address(stock), _stockConfig()); // 100 bps
        r = _mintR(drop, alice, 1);
        assertEq(r.fallbackMask, 0, "credits at 100 bps");
        assertEq(r.stockIn[0], 49_995_000);
    }

    // ------------------------------------------------------------ ETH feed age (I-36)

    // @matrix I-36
    /// convert's ETH leg: ETH/USD aged exactly ETH_FEED_MAX_AGE converts, one second more
    /// is StaleFeed (ConvertFailed, backing stays pending).
    function test_I_ethFeedAge_maxAccepted_plusOneStale() public {
        _mint(drop, alice, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1);
        StockConverter cv = StockConverter(redeemer.converter());
        uint256 maxAge = cv.ETH_FEED_MAX_AGE();
        assertEq(maxAge, 3600);
        uint256 pend = redeemer.pendingEth(drop, 1);
        assertGt(pend, 0);

        uint256 old = block.timestamp - maxAge - 1;
        ethFeed.set(ETH_PRICE, 1, old);
        vm.recordLogs();
        assertEq(redeemer.harvestAndConvert(drop, 1, _route()), 0);
        assertEq(_convertFailReason(), abi.encodeWithSelector(StockConverter.StaleFeed.selector, address(ethFeed), old));
        assertEq(redeemer.pendingEth(drop, 1), pend, "still pending");

        ethFeed.set(ETH_PRICE, 1, block.timestamp - maxAge);
        uint256 out = redeemer.harvestAndConvert(drop, 1, _route());
        assertGt(out, 0, "age == max converts");
        assertEq(redeemer.pendingEth(drop, 1), 0);
        assertEq(redeemer.royaltyStock(drop, 1), out);
    }

    // ------------------------------------------------------------ rounding remainders (I-43)

    // @matrix I-43
    /// Fallback with a remainder (6 dec): price 75.000001 USDC, backingBps 3.333, 3 tokens.
    /// each = floor(75_000_001 × 3_333 / 1e4) = 24_997_500; accrued = total − 3 × each.
    /// The payees and the Redeemer hold exactly the payment, nothing more or less.
    function test_I_fallbackRemainder_toAccrued_noValueCreated() public {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 75_000_001;
        p.backingBps = 3333;
        address a = _create(p);
        stockPool.setDown(true);
        uint256 rd0 = usdcT.balanceOf(address(redeemer));
        YolkoMinter.Minted memory r = _mintR(a, alice, 3);
        assertEq(r.fallbackMask, 1);
        uint256 total = 3 * 75_000_001;
        uint256 each = 24_997_500;
        uint256 onPayees;
        for (uint256 id = 1; id <= 3; id++) {
            assertEq(redeemer.pendingUsdc(a, id), each);
            onPayees += usdcT.balanceOf(redeemer.payeeOf(a, id));
        }
        assertEq(onPayees, 3 * each);
        assertEq(redeemer.accruedUsdc(a), total - 3 * each, "remainder accrued");
        assertEq(redeemer.accruedUsdc(a), 150_007_503);
        assertEq(usdcT.balanceOf(address(redeemer)) - rd0 + onPayees, total, "no value created");
        assertEq(usdcT.balanceOf(address(minter)), 0, "P15");
    }

    // @matrix I-43
    /// Credit with a remainder (8 dec): got not divisible by n and per × bps not by 1e4.
    /// per = floor(got / 3), each = floor(per × 3.333 / 1e4); the creator takes got − 3 × each,
    /// and the wallet holds exactly got.
    function test_I_creditRemainder_toCreator_noValueCreated() public {
        DropController.DropParams memory p = _params();
        p.backingBps = 3333;
        address a = _create(p);
        _setStockPrice(100_000_001, 150e6); // 225 USDC -> 150_000_001 raw stock
        address w = redeemer.walletOf(creator);
        uint256 w0 = stock.balanceOf(w);
        YolkoMinter.Minted memory r = _mintR(a, alice, 3);
        assertEq(r.fallbackMask, 0);
        uint256 got = r.stockIn[0];
        assertEq(got, 150_000_001);
        uint256 each = (got / 3) * 3333 / 10_000;
        assertEq(each, 16_665_000);
        for (uint256 id = 1; id <= 3; id++) {
            assertEq(redeemer.mintStockOf(a, id), each);
        }
        assertEq(redeemer.creatorStock(a, address(stock)), got - 3 * each, "remainder to creator");
        assertEq(redeemer.mintBackingOutstanding(a, address(stock)) + redeemer.creatorStock(a, address(stock)), got);
        assertEq(stock.balanceOf(w) - w0, got, "custody = got");
    }

    // ------------------------------------------------------------ helpers

    function _create(DropController.DropParams memory p) internal returns (address a) {
        vm.prank(creator);
        a = controller.createDrop(p);
        deployer.verifyDrop(stack, a);
    }

    function _mintR(address a, address to, uint256 q) internal returns (YolkoMinter.Minted memory r) {
        uint256 pay = uint256(minter.saleOf(a).priceUsdc) * q;
        usdcT.mint(to, pay);
        vm.deal(to, to.balance + REWARD * q);
        vm.startPrank(to);
        usdcT.approve(address(minter), pay);
        r = minter.mintWithUsdc{value: REWARD * q}(a, q, to, _legs());
        vm.stopPrank();
    }

    function _expectClosed(address a, uint64 start, uint64 end) internal {
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, alice.balance + REWARD);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.SaleClosed.selector, start, end));
        minter.mintWithUsdc{value: REWARD}(a, 1, alice, _legs());
        vm.stopPrank();
    }

    function _convertFailReason() internal returns (bytes memory reason) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == Redeemer.ConvertFailed.selector) return abi.decode(logs[i].data, (bytes));
        }
        revert("no ConvertFailed");
    }
}
