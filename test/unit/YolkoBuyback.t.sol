// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {YolkoBuyback} from "../../src/YolkoBuyback.sol";
import {CLPools} from "../../src/lib/CLPools.sol";
import {MockCLPool, MockCLFactory} from "../utils/MockCL.sol";
import {MockUSDC, MockWETH} from "../utils/MockTokens.sol";
import {MockYolko, MockConverterView, MockPoolManager} from "../utils/BuybackMocks.sol";

/// D112 step 1: YolkoBuyback unit tests (mocked pools). Route on Base: YolkoBuyback.fork.t.sol.
contract YolkoBuybackTest is Test {
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    MockUSDC usdc;
    MockWETH weth;
    MockYolko yolko;
    MockCLPool ethPool;
    MockCLFactory f1;
    MockCLFactory f2;
    MockConverterView conv;
    MockPoolManager pm;
    YolkoBuyback bb;

    address safe = makeAddr("safe");
    address keeper = makeAddr("keeper");
    address stranger = makeAddr("stranger");

    function setUp() public {
        usdc = new MockUSDC();
        weth = new MockWETH();
        yolko = new MockYolko();
        f1 = new MockCLFactory();
        f2 = new MockCLFactory();
        // 1 USDC (1e6) = 1/3000 WETH: raw WETH per raw USDC = 1e12 / 3000
        ethPool = new MockCLPool(address(usdc), address(weth), 100, 1e12, 3000);
        f1.register(ethPool);
        vm.deal(address(this), 1_000 ether);
        weth.deposit{value: 1_000 ether}();
        weth.transfer(address(ethPool), 1_000 ether);
        conv = new MockConverterView(address(usdc), address(weth), address(f1), address(f2));
        pm = new MockPoolManager(address(weth), address(yolko), 50_000_000e18); // 50M YOLKO per WETH
        yolko.mint(address(pm), 1e30);
        bb = _deploy(safe, keeper);
    }

    function _deploy(address owner_, address keeper_) internal returns (YolkoBuyback) {
        return new YolkoBuyback(
            owner_, keeper_, address(conv), address(ethPool), address(pm), address(yolko), address(0x4444), 0x800000, 200
        );
    }

    function _fund(uint256 a) internal {
        usdc.mint(address(bb), a);
    }

    function _expectedOut(uint256 usdcIn) internal pure returns (uint256) {
        return (usdcIn * 1e12 / 3000) * 50_000_000;
    }

    // ------------------------------------------------------------------ happy path

    function test_buyback_burnsToDead_spendsExactUsdc() public {
        _fund(1_500e6);
        uint256 exp = _expectedOut(1_000e6);
        vm.expectEmit(address(bb));
        emit YolkoBuyback.Buyback(1_000e6, exp);
        vm.prank(keeper);
        uint256 out = bb.buybackAndBurn(1_000e6, exp, block.timestamp);
        assertEq(out, exp);
        assertEq(yolko.balanceOf(DEAD), exp);
        assertEq(usdc.balanceOf(address(bb)), 500e6);
        assertEq(weth.balanceOf(address(bb)), 0);
        assertEq(yolko.balanceOf(address(bb)), 0);
    }

    function test_totals_accumulate_andIgnoreReverts() public {
        _fund(30e6);
        vm.startPrank(keeper);
        uint256 a = bb.buybackAndBurn(10e6, 1, block.timestamp);
        vm.warp(block.timestamp + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BelowMinOut.selector, _expectedOut(10e6), type(uint256).max));
        bb.buybackAndBurn(10e6, type(uint256).max, block.timestamp);
        uint256 b = bb.buybackAndBurn(20e6, 1, block.timestamp);
        vm.stopPrank();
        assertEq(bb.totalUsdcSpent(), 30e6);
        assertEq(bb.totalYolkoBurned(), a + b);
        vm.prank(safe);
        bb.sweep(address(usdc), safe); // a sweep is not a buyback
        assertEq(bb.totalUsdcSpent(), 30e6);
    }

    function test_buyback_atCapExactly() public {
        _fund(1_000e6);
        vm.prank(keeper);
        bb.buybackAndBurn(1_000e6, 1, block.timestamp);
        assertEq(usdc.balanceOf(address(bb)), 0);
    }

    function test_strayDust_doesNotBlock() public {
        _fund(10e6);
        vm.prank(address(pm));
        yolko.transfer(address(bb), 7); // stray YOLKO stays, untouched
        vm.prank(keeper);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
        assertEq(yolko.balanceOf(address(bb)), 7);
    }

    // ------------------------------------------------------------------ guards

    function test_notKeeper_reverts() public {
        _fund(10e6);
        vm.prank(stranger);
        vm.expectRevert(YolkoBuyback.NotKeeper.selector);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
        vm.prank(safe); // the owner is not the keeper either
        vm.expectRevert(YolkoBuyback.NotKeeper.selector);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
    }

    function test_zeroMinOut_reverts() public {
        _fund(10e6);
        vm.prank(keeper);
        vm.expectRevert(YolkoBuyback.BadMinOut.selector);
        bb.buybackAndBurn(10e6, 0, block.timestamp);
    }

    function test_overCap_reverts() public {
        _fund(2_000e6);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BuybackTooLarge.selector, 1_000e6 + 1));
        bb.buybackAndBurn(1_000e6 + 1, 1, block.timestamp);
    }

    function test_zeroIn_reverts() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BuybackTooLarge.selector, 0));
        bb.buybackAndBurn(0, 1, block.timestamp);
    }

    function test_overBalance_reverts() public {
        _fund(5e6);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.InsufficientUsdc.selector, 6e6, 5e6));
        bb.buybackAndBurn(6e6, 1, block.timestamp);
    }

    function test_belowMinOut_reverts() public {
        _fund(10e6);
        uint256 exp = _expectedOut(10e6);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BelowMinOut.selector, exp, exp + 1));
        bb.buybackAndBurn(10e6, exp + 1, block.timestamp);
    }

    function test_v4PartialFill_reverts() public {
        _fund(10e6);
        pm.setPayShortBy(1);
        vm.prank(keeper);
        vm.expectPartialRevert(YolkoBuyback.PartialFill.selector);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
    }

    function test_v4ZeroOut_reverts() public {
        _fund(10e6);
        pm.setZeroOut(true);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BelowMinOut.selector, 0, 1));
        bb.buybackAndBurn(10e6, 1, block.timestamp);
    }

    function test_clOverAsk_reverts() public {
        _fund(10e6);
        ethPool.setOverAsk(1);
        vm.prank(keeper);
        vm.expectPartialRevert(YolkoBuyback.PartialFill.selector);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
    }

    function test_unlockCallbackFromStranger_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BadCallback.selector, address(this)));
        bb.unlockCallback(abi.encode(uint256(1)));
        // the PoolManager itself, outside our own unlock
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BadCallback.selector, address(pm)));
        pm.poke(address(bb), abi.encode(uint256(1)));
    }

    function test_swapCallbackOutsideSwap_reverts() public {
        _fund(10e6);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BadCallback.selector, address(ethPool)));
        ethPool.pokeCallback(address(bb), 10e6, 0);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BadCallback.selector, address(this)));
        bb.uniswapV3SwapCallback(10e6, 0, "");
        assertEq(usdc.balanceOf(address(bb)), 10e6);
    }

    function test_noReceive() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(bb).call{value: 1}("");
        assertFalse(ok);
    }

    // ------------------------------------------------------------------ owner

    function test_setKeeper_ownerOnly_andStops() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        bb.setKeeper(stranger);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        bb.setKeeper(keeper);

        address k2 = makeAddr("k2");
        vm.expectEmit(address(bb));
        emit YolkoBuyback.KeeperSet(k2);
        vm.prank(safe);
        bb.setKeeper(k2);
        assertEq(bb.keeper(), k2);

        vm.prank(safe);
        bb.setKeeper(address(0));
        _fund(10e6);
        vm.prank(k2);
        vm.expectRevert(YolkoBuyback.NotKeeper.selector);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
    }

    function test_sweep_usdcIncluded_ownerOnly() public {
        _fund(123e6);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        bb.sweep(address(usdc), keeper);

        vm.expectEmit(address(bb));
        emit YolkoBuyback.Swept(address(usdc), safe, 123e6);
        vm.prank(safe);
        bb.sweep(address(usdc), safe);
        assertEq(usdc.balanceOf(safe), 123e6);
        assertEq(usdc.balanceOf(address(bb)), 0);
    }

    function test_sweep_badRecipient_reverts() public {
        vm.startPrank(safe);
        vm.expectRevert(YolkoBuyback.ZeroAddress.selector);
        bb.sweep(address(usdc), address(0));
        vm.expectRevert(YolkoBuyback.ZeroAddress.selector);
        bb.sweep(address(usdc), address(bb));
        vm.stopPrank();
    }

    function test_renounce_disabled() public {
        vm.prank(safe);
        vm.expectRevert(YolkoBuyback.RenounceDisabled.selector);
        bb.renounceOwnership();
        assertEq(bb.owner(), safe);
    }

    function test_ownership_twoStep() public {
        address next = makeAddr("next");
        vm.prank(safe);
        bb.transferOwnership(next);
        assertEq(bb.owner(), safe);
        vm.prank(next);
        bb.acceptOwnership();
        assertEq(bb.owner(), next);
    }

    // ------------------------------------------------------------------ constructor

    function test_constructor_wiring() public view {
        assertEq(bb.owner(), safe);
        assertEq(bb.keeper(), keeper);
        assertEq(bb.usdc(), address(usdc));
        assertEq(bb.weth(), address(weth));
        assertEq(bb.ethPool(), address(ethPool));
        assertEq(bb.poolManager(), address(pm));
        assertEq(bb.yolko(), address(yolko));
        assertEq(bb.yolkoFee(), 0x800000);
        assertEq(bb.yolkoTickSpacing(), 200);
        assertEq(bb.MAX_PER_CALL(), 1_000e6);
    }

    function test_constructor_rejectsBadConfig() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        _deploy(address(0), keeper);
        vm.expectRevert(YolkoBuyback.ZeroAddress.selector);
        _deploy(safe, address(0));

        vm.expectRevert(YolkoBuyback.BadConfig.selector); // codeless PoolManager
        new YolkoBuyback(safe, keeper, address(conv), address(ethPool), address(0xBEEF), address(yolko), address(0), 0, 200);
        vm.expectRevert(YolkoBuyback.BadConfig.selector); // YOLKO = WETH
        new YolkoBuyback(safe, keeper, address(conv), address(ethPool), address(pm), address(weth), address(0), 0, 200);
        vm.expectRevert(YolkoBuyback.BadConfig.selector); // YOLKO = USDC
        new YolkoBuyback(safe, keeper, address(conv), address(ethPool), address(pm), address(usdc), address(0), 0, 200);

        MockCLPool rogue = new MockCLPool(address(usdc), address(weth), 100, 1e12, 3000); // not in a factory
        vm.expectRevert(abi.encodeWithSelector(CLPools.PoolNotCanonical.selector, address(rogue)));
        new YolkoBuyback(safe, keeper, address(conv), address(rogue), address(pm), address(yolko), address(0), 0, 200);
    }

    // ------------------------------------------------------------------ S96: deadline + interval

    function test_deadlinePassed_reverts() public {
        _fund(10e6);
        vm.warp(1_000_000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.Expired.selector, 999_999));
        bb.buybackAndBurn(10e6, 1, 999_999);
        vm.prank(keeper);
        bb.buybackAndBurn(10e6, 1, 1_000_000); // deadline == now is still valid
    }

    function test_interval_secondCallWithinHour_reverts() public {
        _fund(30e6);
        vm.warp(1_000_000);
        vm.prank(keeper);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
        assertEq(bb.lastBuybackAt(), 1_000_000);
        vm.warp(1_000_000 + 1 hours - 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.TooSoon.selector, 1_000_000 + 1 hours));
        bb.buybackAndBurn(10e6, 1, block.timestamp);
        vm.warp(1_000_000 + 1 hours);
        vm.prank(keeper);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
        assertEq(bb.lastBuybackAt(), 1_000_000 + 1 hours);
    }

    /// S96 F1: a stolen key gets one call per hour, not the whole balance in one block.
    function test_interval_oneCallPerBlock_stolenKey() public {
        _fund(10_000e6);
        vm.startPrank(keeper);
        bb.buybackAndBurn(1_000e6, 1, block.timestamp);
        for (uint256 i; i < 9; i++) {
            vm.expectRevert();
            bb.buybackAndBurn(1_000e6, 1, block.timestamp);
        }
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(bb)), 9_000e6);
    }

    function test_interval_failedCall_doesNotStartTimer() public {
        _fund(10e6);
        vm.warp(1_000_000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BelowMinOut.selector, _expectedOut(10e6), type(uint256).max));
        bb.buybackAndBurn(10e6, type(uint256).max, block.timestamp);
        assertEq(bb.lastBuybackAt(), 0);
        vm.prank(keeper);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
    }

    function test_interval_survivesKeeperChange() public {
        _fund(20e6);
        vm.prank(keeper);
        bb.buybackAndBurn(10e6, 1, block.timestamp);
        address k2 = makeAddr("k2");
        vm.prank(safe);
        bb.setKeeper(k2);
        vm.prank(k2);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.TooSoon.selector, block.timestamp + 1 hours));
        bb.buybackAndBurn(10e6, 1, block.timestamp);
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_capAndMinOut(uint256 usdcIn, uint256 minOut, uint256 bal) public {
        bal = bound(bal, 0, 5_000e6);
        _fund(bal);
        uint256 deadBefore = yolko.balanceOf(DEAD);
        vm.prank(keeper);
        try bb.buybackAndBurn(usdcIn, minOut, block.timestamp) returns (uint256 out) {
            assertGt(minOut, 0);
            assertGt(usdcIn, 0);
            assertLe(usdcIn, bb.MAX_PER_CALL());
            assertLe(usdcIn, bal);
            assertGe(out, minOut);
            assertEq(out, _expectedOut(usdcIn));
            assertEq(yolko.balanceOf(DEAD) - deadBefore, out);
            assertEq(usdc.balanceOf(address(bb)), bal - usdcIn);
        } catch {
            assertEq(usdc.balanceOf(address(bb)), bal);
            assertEq(yolko.balanceOf(DEAD), deadBefore);
            assertTrue(
                minOut == 0 || usdcIn == 0 || usdcIn > bb.MAX_PER_CALL() || usdcIn > bal
                    || _expectedOut(usdcIn) < minOut
            );
        }
    }
}
