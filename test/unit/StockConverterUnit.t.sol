// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockWETH, MockUSDC} from "../utils/MockTokens.sol";
import {MockCLPool, MockCLFactory, MockFeed} from "../utils/MockCL.sol";

/// A CL factory that exposes `poolImplementation()` (P29), unlike MockCLFactory.
contract ImplFactory {
    address public immutable poolImplementation;

    constructor(address impl) {
        poolImplementation = impl;
    }

    function getPool(address, address, int24) external pure returns (address) {
        return address(0);
    }
}

/// Builds a converter (so it is its `redeemer`), converts, then has the same pool call
/// the swap callback again inside the same call; returns that call's revert data.
contract ConvertThenPoke {
    StockConverter public immutable conv;

    constructor(address reg, address weth, address usdc, address ethFeed, address f1, address f2, address seq) {
        conv = new StockConverter(reg, weth, usdc, ethFeed, f1, f2, seq, 100);
    }

    function run(address stock, uint256 usdcIn, address to, address ethPool, MockCLPool pool)
        external
        returns (bytes memory reason)
    {
        conv.convert(stock, usdcIn, to, ethPool, address(pool), 0);
        try pool.pokeCallback(address(conv), int256(usdcIn), 0) {} catch (bytes memory r) {
            reason = r;
        }
    }
}

/// K-08 (S61): StockConverter called directly (this test is its `redeemer`), one test
/// per mutant the 2026-12-03 mutation run left alive. Prices: ETH 3000, stock 150, so
/// 300 USDC buys 2 stock (2e8) and the fresh feed floor at 100 bps is 1.98e8.
contract StockConverterUnitTest is Test {
    YolkoRegistry registry;
    MockWETH weth;
    MockUSDC usdc;
    MockB20 stock;
    MockCLFactory cl1;
    MockCLFactory cl2;
    MockCLPool ethPool;
    MockCLPool stockPool;
    MockFeed ethFeed;
    MockFeed stockFeed;
    MockFeed sequencer;
    StockConverter conv;
    address to = makeAddr("custody");

    uint256 constant USDC_IN = 300e6;
    uint256 constant STOCK_OUT = 2e8;

    function setUp() public {
        vm.warp(1_800_000_000); // sequencer up since startedAt = 1: grace long passed
        registry = new YolkoRegistry(address(this));
        weth = new MockWETH();
        usdc = new MockUSDC();
        stock = new MockB20();
        cl1 = new MockCLFactory();
        cl2 = new MockCLFactory();
        ethFeed = new MockFeed(8, 3000e8);
        stockFeed = new MockFeed(8, 150e8);
        sequencer = new MockFeed(0, 0);
        ethPool = new MockCLPool(address(weth), address(usdc), 50, 3000e6, 1e18);
        cl2.register(ethPool);
        usdc.mint(address(ethPool), 1e15);
        stockPool = _poolFor(stock);
        _list(stock, type(uint128).max);
        conv = _converter(address(ethFeed), address(cl1), address(cl2));
    }

    function _poolFor(MockB20 s) internal returns (MockCLPool p) {
        p = new MockCLPool(address(usdc), address(s), 10, 1e8, 150e6);
        cl1.register(p);
        s.mint(address(p), 1e14);
    }

    function _list(MockB20 s, uint128 cap) internal {
        registry.setStock(address(s), YolkoRegistry.StockConfig(true, 1, 100, cap, address(stockFeed)));
    }

    function _converter(address ethFeed_, address f1, address f2) internal returns (StockConverter) {
        return new StockConverter(address(registry), address(weth), address(usdc), ethFeed_, f1, f2, address(sequencer), 100);
    }

    /// Funds `c` like the Redeemer does (USDC in first, ETH as msg.value), then converts.
    function _try(StockConverter c, MockB20 s, uint256 usdcIn, uint256 eth, MockCLPool pool, uint256 minOut)
        internal
        returns (bool ok, bytes memory ret)
    {
        usdc.mint(address(c), usdcIn);
        vm.deal(address(this), eth);
        (ok, ret) = address(c).call{value: eth}(
            abi.encodeCall(StockConverter.convert, (address(s), usdcIn, to, address(ethPool), address(pool), minOut))
        );
    }

    function _ok(uint256 usdcIn, uint256 minOut) internal returns (uint256) {
        (bool ok, bytes memory ret) = _try(conv, stock, usdcIn, 0, stockPool, minOut);
        assertTrue(ok, "converts");
        return abi.decode(ret, (uint256));
    }

    function _fails(uint256 usdcIn, uint256 minOut, bytes memory reason) internal {
        (bool ok, bytes memory ret) = _try(conv, stock, usdcIn, 0, stockPool, minOut);
        assertFalse(ok, "reverts");
        assertEq(ret, reason, "reason");
    }

    /// Moves the stock pool to `bps` of the feed price, whichever token sorts first.
    function _stockPoolAt(uint256 bps) internal {
        uint256 n = 1e8 * bps / 10_000;
        if (stockPool.token0() == address(usdc)) stockPool.setPrice(n, 150e6);
        else stockPool.setPrice(150e6, n);
    }

    /// Mutants 151 (minStock left 0) and 152 (caller floor branch reverts): with no caller
    /// floor the feed floor binds; a caller floor above it binds instead.
    function test_floor_feedBindsWithoutCallerFloor_callerAboveBinds() public {
        _stockPoolAt(9800); // 2 % under the feed, beyond maxSlippageBps 100
        _fails(USDC_IN, 0, abi.encodeWithSelector(StockConverter.BelowMinOut.selector, 1.96e8, 1.98e8));
        _stockPoolAt(10_000);
        assertEq(_ok(USDC_IN, 1.99e8), STOCK_OUT, "caller floor above the feed floor, met");
        _fails(USDC_IN, STOCK_OUT + 1, abi.encodeWithSelector(StockConverter.BelowMinOut.selector, STOCK_OUT, STOCK_OUT + 1));
    }

    /// Mutant 215 (`out < minOut` -> `<=`): an output equal to the floor converts.
    function test_atLeast_exactFloorConverts() public {
        assertEq(_ok(USDC_IN, STOCK_OUT), STOCK_OUT);
        assertEq(stock.balanceOf(to), STOCK_OUT);
    }

    /// Mutant 215 (`out == 0` -> `out < 0`): a zero output reverts even when every floor
    /// rounds to 0 (1 raw USDC buys 0 raw stock).
    function test_atLeast_zeroOutputReverts_atZeroFloor() public {
        assertEq(conv.stockFloor(address(stock), 1), 0, "feed floor rounds to 0");
        _fails(1, 0, abi.encodeWithSelector(StockConverter.BelowMinOut.selector, 0, 0));
    }

    /// Mutant 103 (`>` -> `>=`): a total equal to maxClaimUSDC converts, one unit over reverts.
    function test_claimCap_boundary() public {
        _list(stock, uint128(USDC_IN));
        assertEq(_ok(USDC_IN, 0), STOCK_OUT);
        _fails(USDC_IN + 1, 0, abi.encodeWithSelector(StockConverter.OverClaimCap.selector, USDC_IN + 1, USDC_IN));
    }

    /// Mutant 162 (`owed != in` -> `owed < in`): a pool asking for more than the input is refused.
    function test_callback_overAskingPoolReverts() public {
        stockPool.setOverAsk(1);
        _fails(USDC_IN, 0, abi.encodeWithSelector(StockConverter.PartialFill.selector, USDC_IN + 1, USDC_IN));
    }

    /// Mutant 232 (`_swapPool = address(0)` removed): after a swap the same pool can not
    /// be paid again in the same transaction. Foundry clears transient storage between
    /// the test's top-level calls, so the swap and the second callback run in one call.
    function test_callback_clearedAfterSwap() public {
        ConvertThenPoke h = new ConvertThenPoke(
            address(registry), address(weth), address(usdc), address(ethFeed), address(cl1), address(cl2), address(sequencer)
        );
        usdc.mint(address(h.conv()), USDC_IN);
        bytes memory reason = h.run(address(stock), USDC_IN, to, address(ethPool), stockPool);
        assertEq(stock.balanceOf(to), STOCK_OUT, "the swap itself converted");
        assertEq(reason, abi.encodeWithSelector(StockConverter.BadCallback.selector, address(stockPool)));
    }

    /// Mutant 200 (`answer != 0` -> `> 0`): a negative sequencer answer is "down" too.
    function test_sequencer_negativeAnswerIsDown() public {
        sequencer.set(-1, 1, block.timestamp);
        _fails(USDC_IN, 0, abi.encodeWithSelector(StockConverter.SequencerDown.selector));
    }

    /// Mutant 24 (26 hours -> 26 seconds / 26 minutes): a stock feed exactly 26 h old
    /// converts, one second older is stale (D16).
    function test_stockFeed_maxAgeBoundary() public {
        stockFeed.set(150e8, 1, block.timestamp - 26 hours);
        assertEq(_ok(USDC_IN, 0), STOCK_OUT);
        stockFeed.set(150e8, 1, block.timestamp - 26 hours - 1);
        _fails(USDC_IN, 0, abi.encodeWithSelector(StockConverter.StaleFeed.selector, address(stockFeed), block.timestamp - 26 hours - 1));
    }

    /// Mutant 192 (`now - updatedAt` -> `now % updatedAt`): a feed that never updated
    /// (updatedAt 0) is stale for convert and takes the stale floor (500 bps) in stockFloor.
    function test_feed_updatedAtZero_isStale() public {
        stockFeed.set(150e8, 1, 0);
        _fails(USDC_IN, 0, abi.encodeWithSelector(StockConverter.StaleFeed.selector, address(stockFeed), 0));
        assertEq(conv.stockFloor(address(stock), USDC_IN), STOCK_OUT * 9500 / 10_000);
    }

    /// Mutant 169 (`efd - 6` -> `efd % 6`, equal at 8 decimals): an 18-decimal ETH/USD
    /// feed prices the ETH leg right (1 ETH = 3000 USDC = 20 stock).
    function test_ethLeg_18DecimalFeed() public {
        StockConverter c = _converter(address(new MockFeed(18, 3000e18)), address(cl1), address(cl2));
        (bool ok, bytes memory ret) = _try(c, stock, 0, 1 ether, stockPool, 0);
        assertTrue(ok, "converts");
        assertEq(abi.decode(ret, (uint256)), 20e8);
    }

    /// Mutants 83/84 (poolImpl assignments removed): the constructor reads each factory's
    /// pool implementation (P29); a factory without one leaves 0 (getPool fallback).
    function test_constructor_readsPoolImplementations() public {
        address i1 = makeAddr("impl1");
        address i2 = makeAddr("impl2");
        StockConverter c = _converter(address(ethFeed), address(new ImplFactory(i1)), address(new ImplFactory(i2)));
        assertEq(c.poolImpl1(), i1);
        assertEq(c.poolImpl2(), i2);
        assertEq(conv.poolImpl1(), address(0), "MockCLFactory has none");
    }

    /// Mutants 229 (price-limit ternary -> true / false): each swap direction gets the
    /// limit on its own side; a strict pool (like a real one) refuses the wrong side.
    function test_swap_priceLimitPerDirection() public {
        // A second stock on the other side of USDC (pools order tokens by address, P30).
        address at = address(stock) < address(usdc) ? address(type(uint160).max - 0xffff) : address(0x10000);
        deployCodeTo("MockB20.sol:MockB20", at);
        MockB20 other = MockB20(at);
        assertTrue((address(other) < address(usdc)) != (address(stock) < address(usdc)), "a stock on each side of USDC");
        MockCLPool otherPool = _poolFor(other);
        _list(other, type(uint128).max);
        stockPool.setStrictLimit(true);
        otherPool.setStrictLimit(true);
        ethPool.setStrictLimit(true);
        (bool ok, bytes memory ret) = _try(conv, stock, USDC_IN, 0, stockPool, 0);
        assertTrue(ok, "one direction");
        assertEq(abi.decode(ret, (uint256)), STOCK_OUT);
        (ok, ret) = _try(conv, other, USDC_IN, 0, otherPool, 0);
        assertTrue(ok, "the other direction");
        assertEq(abi.decode(ret, (uint256)), STOCK_OUT);
        (ok,) = _try(conv, stock, 0, 0.1 ether, stockPool, 0);
        assertTrue(ok, "ETH leg");
    }

    receive() external payable {}
}
