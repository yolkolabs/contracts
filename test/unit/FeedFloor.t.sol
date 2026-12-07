// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup} from "../utils/Backed721Setup.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {DropController} from "../../src/DropController.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {IAggregator} from "../../src/interfaces/IStockSwap.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockCLPool} from "../utils/MockCL.sol";

/// Burns every gas unit it is given (a feed or a nested callee that runs out of gas).
contract Eater {
    fallback() external {
        uint256 x;
        while (true) {
            x++;
        }
    }
}

/// MM-2: a canonical-looking pool that spends its own gas down to `burnUntil`, then makes
/// one nested call that runs out of gas (as a costly token transfer or callback would),
/// and bubbles the failure like a real pool does.
contract NestedOogPool {
    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;
    uint256 public burnUntil = type(uint256).max;
    Eater public eater = new Eater();

    constructor(address a, address b, int24 ts) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        tickSpacing = ts;
    }

    function setBurnUntil(uint256 g) external {
        burnUntil = g;
    }

    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256) {
        uint256 until = burnUntil;
        uint256 x;
        while (gasleft() > until) {
            x++;
        }
        (bool ok,) = address(eater).call("");
        require(ok, "nested call failed");
        return (0, 0);
    }
}

/// F1b (plan (internal doc), P35, P38–P40): the
/// minter's per-leg feed floor. A leg whose stock is worth less than the feed says, by more
/// than the tolerance, falls back to USDC (P12) instead of being credited. Tolerance:
/// registry maxSlippageBps (100 here) on a fresh feed with the sequencer up, 500 bps on the
/// last answer otherwise (no age limit). A feed that cannot be read: fallback.
contract FeedFloorTest is Backed721Setup {
    address alice = makeAddr("alice");
    // Mock pool price: 1e8 raw stock per 150e6 raw USDC (STOCK_PRICE). `_worse(bps)` moves it.
    uint256 constant FAIR_NUM = 1e8;
    uint256 constant FAIR_DEN = uint256(STOCK_PRICE) / 100;

    function setUp() public {
        _setUpStack();
    }

    function _mintL(address dr, address who, uint256 q, YolkoMinter.Legs memory l)
        internal
        returns (YolkoMinter.Minted memory r)
    {
        uint256 pay = uint256(PRICE_USDC) * q;
        usdcT.mint(who, pay);
        vm.deal(who, who.balance + REWARD * q);
        vm.startPrank(who);
        usdcT.approve(address(minter), pay);
        r = minter.mintWithUsdc{value: REWARD * q}(dr, q, who, l);
        vm.stopPrank();
    }

    /// The stock pool pays `bps` less stock than the feed price.
    function _worse(uint256 bps) internal {
        _setStockPrice(FAIR_NUM * (10_000 - bps), FAIR_DEN * 10_000);
    }

    function _credited(YolkoMinter.Minted memory r) internal pure {
        assertEq(r.fallbackMask, 0, "credited");
        assertGt(r.stockIn[0], 0, "stock in");
    }

    function _fellBack(address dr, YolkoMinter.Minted memory r, uint256 q, uint256 accrued0) internal view {
        assertEq(r.fallbackMask, 1, "fell back");
        assertEq(r.stockIn[0], 0, "no stock credited");
        _assertMintDeferred(dr, r.firstTokenId, q, accrued0);
    }

    // ------------------------------------------------------------------ MM-1

    /// MM-1: the payer opens a canonical pool at a fresh tickSpacing, prices it at 1 raw
    /// stock per 75 USDC and mints with min 0. Before F1b the leg was credited with 3 raw
    /// units and the whole price sat in the payer's pool (creator 3 raw units instead of
    /// MINT_CREATOR × 3). Now the group falls back: the price arrives in full as USDC.
    function test_MM1_selfPricedCanonicalPool_fallsBack() public whenBuilt {
        MockCLPool own = new MockCLPool(address(usdcT), address(stock), 200, 1, uint256(PRICE_USDC));
        cl1.register(own);
        stock.mint(address(own), 100);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        YolkoMinter.Minted memory r = _mintL(drop, alice, 3, _legs1(address(own), 0));
        _fellBack(drop, r, 3, accrued0);
        assertEq(redeemer.creatorStock(drop, address(stock)), 0, "creator: no dust stock");
        assertEq(usdcT.balanceOf(address(own)), 0, "nothing reached the payer's pool");
    }

    // ------------------------------------------------------------------ fresh feed (P38)

    function test_P38_fresh_within100bps_credited() public whenBuilt {
        _worse(90);
        _credited(_mintL(drop, alice, 2, _legs()));
    }

    function test_P38_fresh_beyond100bps_fallsBack() public whenBuilt {
        _worse(150);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 2, _legs()), 2, accrued0);
    }

    /// The registry's per-stock value is read, not a constant: widen it to 300 bps.
    function test_P38_registryToleranceIsRead() public whenBuilt {
        (bool a, uint8 t,, uint128 cap, address f) = registry.allowedStocks(address(stock));
        registry.setStock(address(stock), _cfg(a, t, 300, cap, f));
        _worse(250);
        _credited(_mintL(drop, alice, 1, _legs()));
    }

    // ------------------------------------------------------------------ stale / sequencer (P39)

    function _staleBy(uint256 dt) internal {
        vm.warp(block.timestamp + dt);
    }

    function test_P39_stale_lastPrice_within500bps_credited() public whenBuilt {
        _staleBy(3 days);
        _worse(450);
        _credited(_mintL(drop, alice, 2, _legs()));
    }

    function test_P39_stale_beyond500bps_fallsBack() public whenBuilt {
        _staleBy(3 days);
        _worse(600);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 2, _legs()), 2, accrued0);
    }

    /// No age limit: a 20-day-old answer still prices the floor.
    function test_P39_stale_noAgeLimit() public whenBuilt {
        _staleBy(20 days);
        _credited(_mintL(drop, alice, 1, _legs()));
        _worse(600);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        YolkoMinter.Minted memory r = _mintL(drop, alice, 1, _legs());
        _fellBack(drop, r, 1, accrued0);
    }

    function test_P39_sequencerGrace_wideTolerance() public whenBuilt {
        sequencer.set(0, block.timestamp, block.timestamp); // just restarted: in grace
        _worse(300);
        _credited(_mintL(drop, alice, 1, _legs()));
        _worse(600);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 1, _legs()), 1, accrued0);
    }

    function test_P39_sequencerDown_wideTolerance() public whenBuilt {
        sequencer.set(1, 1, block.timestamp);
        _worse(300);
        _credited(_mintL(drop, alice, 1, _legs()));
    }

    // ------------------------------------------------------------------ unreadable feed (P39)

    function test_P39_zeroAnswer_fallsBack() public whenBuilt {
        stockFeed.set(0, 1, block.timestamp);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 1, _legs()), 1, accrued0);
    }

    function test_P39_futureUpdatedAt_fallsBack() public whenBuilt {
        stockFeed.set(STOCK_PRICE, 1, block.timestamp + 1);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 1, _legs()), 1, accrued0);
    }

    function test_P39_revertingFeed_fallsBack() public whenBuilt {
        vm.mockCallRevert(address(stockFeed), abi.encodeWithSelector(IAggregator.latestRoundData.selector), "down");
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 1, _legs()), 1, accrued0);
    }

    function test_P39_revertingSequencerFeed_fallsBack() public whenBuilt {
        vm.mockCallRevert(address(sequencer), abi.encodeWithSelector(IAggregator.latestRoundData.selector), "down");
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 1, _legs()), 1, accrued0);
    }

    /// A feed that eats all gas: the floor read has fixed gas, so the mint still goes
    /// through (fallback) and its cost does not depend on the tx gas limit.
    function test_P40_gasEatingFeed_fallsBack_boundedGas() public whenBuilt {
        vm.etch(address(stockFeed), type(Eater).runtimeCode);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        uint256 g = gasleft();
        YolkoMinter.Minted memory r = _mintL(drop, alice, 1, _legs());
        assertLt(g - gasleft(), 1_500_000, "bounded");
        _fellBack(drop, r, 1, accrued0);
    }

    /// Multi-stock: only the group whose pool is under its own feed floor falls back.
    function test_P35_onlyTheCheapGroupFallsBack() public whenBuilt {
        MockB20 s2 = new MockB20();
        (bool a, uint8 t, uint16 bps, uint128 cap,) = registry.allowedStocks(address(stock));
        registry.setStock(address(s2), _cfg(a, t, bps, cap, address(stockFeed)));
        // s2's pool pays 3 % less than the shared feed price
        MockCLPool p2 = new MockCLPool(address(usdcT), address(s2), 10, FAIR_NUM * 97, FAIR_DEN * 100);
        if (p2.token0() != address(usdcT)) p2.setPrice(FAIR_DEN * 100, FAIR_NUM * 97);
        cl1.register(p2);
        s2.mint(address(p2), 1e14);
        DropController.DropParams memory p = _params();
        p.stocks = new address[](2);
        (p.stocks[0], p.stocks[1]) = (address(stock), address(s2));
        vm.prank(creator);
        address dr = controller.createDrop(p);
        YolkoMinter.Legs memory l;
        l.pools = new address[](2);
        l.minStockOutPerToken = new uint256[](2);
        (l.pools[0], l.pools[1]) = (address(stockPool), address(p2));
        YolkoMinter.Minted memory r = _mintL(dr, alice, 4, l);
        assertEq(r.fallbackMask, 2, "only group 1");
        assertEq(r.stockIn[0], 2 * MINT_STOCK, "group 0 credited");
    }

    // ------------------------------------------------------------------ stockFloor values (P40)

    /// 75 USDC at 150 $/stock = 0.5e8 raw stock; less 100 bps fresh, 500 bps stale/grace.
    function test_P40_stockFloor_values() public whenBuilt {
        StockConverter cv = StockConverter(minter.converter());
        assertEq(cv.stockFloor(address(stock), 75e6), 49_500_000, "fresh");
        vm.warp(block.timestamp + cv.STOCK_FEED_MAX_AGE());
        assertEq(cv.stockFloor(address(stock), 75e6), 49_500_000, "at max age: still fresh");
        vm.warp(block.timestamp + 1);
        assertEq(cv.stockFloor(address(stock), 75e6), 47_500_000, "stale");
        stockFeed.set(STOCK_PRICE, 1, block.timestamp);
        sequencer.set(0, block.timestamp - cv.SEQUENCER_GRACE() + 1, block.timestamp);
        assertEq(cv.stockFloor(address(stock), 75e6), 47_500_000, "grace");
        sequencer.set(0, block.timestamp - cv.SEQUENCER_GRACE(), block.timestamp);
        assertEq(cv.stockFloor(address(stock), 75e6), 49_500_000, "grace over");
        vm.expectRevert(abi.encodeWithSelector(StockConverter.StockNotAllowed.selector, alice));
        cv.stockFloor(alice, 75e6);
    }

    /// The floor is inclusive: a leg paying exactly the floor is credited, one raw unit less falls back.
    function test_P40_floorBoundary() public whenBuilt {
        // 1 token: 75 USDC -> exactly 49_500_000 raw stock
        _setStockPrice(49_500_000, 75e6);
        YolkoMinter.Minted memory r = _mintL(drop, alice, 1, _legs());
        _credited(r);
        assertEq(r.stockIn[0], 49_500_000);
        _setStockPrice(49_499_999, 75e6);
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        _fellBack(drop, _mintL(drop, alice, 1, _legs()), 1, accrued0);
    }

    /// The keeper's convert path is unchanged (P39): a stale feed still reverts there.
    function test_P39_convertStillRevertsOnStaleFeed() public whenBuilt {
        StockConverter cv = StockConverter(minter.converter());
        vm.warp(block.timestamp + 2 days);
        vm.prank(address(redeemer));
        vm.expectPartialRevert(StockConverter.StaleFeed.selector);
        cv.convert(address(stock), 0, alice, address(ethPool), address(stockPool), 0);
    }

    // ------------------------------------------------------------------ MM-2

    /// MM-2: LEG_GAS runs out inside a nested frame (63/64 rule); the pool frame keeps
    /// ~LEG_GAS/64. P26: the mint reverts LegOutOfGas instead of falling back.
    function test_MM2_nestedOog_revertsLegOutOfGas() public whenBuilt {
        NestedOogPool np = new NestedOogPool(address(usdcT), address(stock), 300);
        cl1.register(MockCLPool(address(np)));
        uint256[4] memory levels = [type(uint256).max, 400_000, 100_000, 30_000];
        for (uint256 i; i < levels.length; i++) {
            np.setBurnUntil(levels[i]);
            uint256 pay = uint256(PRICE_USDC);
            usdcT.mint(alice, pay);
            vm.deal(alice, alice.balance + REWARD);
            vm.startPrank(alice);
            usdcT.approve(address(minter), pay);
            vm.expectRevert(abi.encodeWithSelector(YolkoMinter.LegOutOfGas.selector, address(np)));
            minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs1(address(np), 0));
            vm.stopPrank();
        }
    }

    function _cfg(bool a, uint8 t, uint16 bps, uint128 cap, address f)
        internal
        pure
        returns (YolkoRegistry.StockConfig memory c)
    {
        c = YolkoRegistry.StockConfig(a, t, bps, cap, f);
    }
}
