// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CLMath} from "../../src/interfaces/IStockSwap.sol";

contract FloorLimitHarness {
    function limit(bool usdcIs0, uint256 usdcIn, uint256 minOut) external pure returns (uint160) {
        return CLMath.floorLimit(usdcIs0, usdcIn, minOut);
    }

    function leg(address pool, bool usdcIs0, uint256 usdcIn, uint256 minOut) external view returns (uint160) {
        return CLMath.legLimit(pool, usdcIs0, usdcIn, minOut);
    }
}

/// slot0 with Slipstream's six words; `p` = sqrtPriceX96, `bad` = revert.
contract Slot0Pool {
    uint160 public p;
    bool public bad;

    function set(uint160 p_, bool bad_) external {
        (p, bad) = (p_, bad_);
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, bool) {
        require(!bad, "down");
        return (p, 0, 0, 0, 0, true);
    }
}

/// D104: CLMath.floorLimit (the floor's own price) and CLMath.legLimit, the price limit of a
/// mint leg and SwapQuoteProbe.quoteAt: floor^2 / start, where a uniform-liquidity swap's
/// average equals the floor.
/// The pool side is fork-tested (MultiStock.fork.t.sol: test_K06_fork_oneSidedPool_mintFallsBack,
/// test_B24_fork_hugeLeg_fallsBackAtFloor, test_P43_fork_probeEqualsMintLeg).
// @matrix K-06 B-24
contract FloorLimitTest is Test {
    FloorLimitHarness h = new FloorLimitHarness();
    Slot0Pool pool = new Slot0Pool();
    uint160 constant MIN = CLMath.MIN_SQRT_RATIO_PLUS_ONE;
    uint160 constant MAX = CLMath.MAX_SQRT_RATIO_MINUS_ONE;

    /// A leg's swap must never revert on its limit: any input gives a limit inside the ratio range.
    function testFuzz_D104_neverReverts_inRange(bool usdcIs0, uint256 usdcIn, uint256 minOut) public view {
        uint160 l = h.limit(usdcIs0, usdcIn, minOut);
        assertGe(l, MIN);
        assertLe(l, MAX);
    }

    /// minOut 0 (SwapQuoteProbe.quote) or an unrepresentable ratio: the ratio limit, as before D104.
    function test_D104_openWithoutFloor() public view {
        assertEq(h.limit(true, 75e6, 0), MIN);
        assertEq(h.limit(false, 75e6, 0), MAX);
        assertEq(h.limit(true, 0, 1), MIN);
        assertEq(h.limit(true, 1, 1 << 64), MIN, "stock per USDC >= 2^64");
        assertEq(h.limit(false, 1 << 64, 1), MAX, "USDC per stock >= 2^64");
    }

    /// The limit is the floor's price: floor(sqrt(num * 2^192 / den)), num/den = stock per
    /// USDC when USDC is token0, USDC per stock otherwise (token1/token0 in both cases).
    function testFuzz_D104_isFloorSqrtPrice(bool usdcIs0, uint128 usdcIn, uint128 minOut) public view {
        vm.assume(usdcIn != 0 && minOut != 0);
        (uint256 num, uint256 den) = usdcIs0 ? (uint256(minOut), uint256(usdcIn)) : (uint256(usdcIn), uint256(minOut));
        vm.assume(num / den < 1 << 64);
        uint256 x = Math.mulDiv(num, 1 << 192, den);
        uint256 l = h.limit(usdcIs0, usdcIn, minOut);
        if (l == MIN || l == MAX) return; // clamped
        assertLe(l * l, x, "rounded down");
        // l = 2^128 - 1 (x near 2^256): (l + 1)^2 = 2^256 does not fit, and any uint256 x is below it.
        // The test's own square overflowed there, not floorLimit (CI 2026-12-03, run 47175625458).
        if (l < type(uint128).max) assertGt((l + 1) * (l + 1), x, "largest such root");
    }

    /// The CI counterexample, pinned: USDC per stock just under 2^64, root = 2^128 - 1.
    function test_D104_isFloorSqrtPrice_topRoot() public view {
        testFuzz_D104_isFloorSqrtPrice(false, type(uint128).max, 1 << 64);
        assertEq(h.limit(false, type(uint128).max, 1 << 64), type(uint128).max);
    }

    /// Real numbers (NVDAc, 75 USDC, feed 157.68 $, floor at 100 bps): USDC is token0, so the
    /// limit sits below the pool's price, and a higher floor means a higher (tighter) limit.
    function test_D104_nvdaExample_monotonic() public view {
        uint256 answer = 15768427900;
        uint256 floor = uint256(75e6) * 1e10 / answer * 9_900 / 10_000;
        uint160 l = h.limit(true, 75e6, floor);
        uint160 tighter = h.limit(true, 75e6, floor + floor / 100);
        assertGt(tighter, l);
        // price = (l / 2^96)^2 stock-raw per USDC-raw ~ floor / 75e6
        uint256 back = Math.mulDiv(uint256(l) * l, 75e6, 1 << 192);
        assertApproxEqAbs(back, floor, 1);
    }

    /// legLimit = floor^2 / start (rounded down), on the far side of the floor from the
    /// start price, so the band it allows is about twice the floor's distance.
    function testFuzz_D104_legLimit_isFloorSquaredOverStart(bool usdcIs0, uint64 startOff, uint32 bps) public {
        uint256 answer = 15768427900; // NVDAc feed, 8 decimals
        uint256 usdcIn = 75e6;
        bps = uint32(bound(bps, 1, 2_000));
        uint256 floor = usdcIn * 1e10 / answer * (10_000 - bps) / 10_000;
        uint160 f = h.limit(usdcIs0, usdcIn, floor);
        // start: the pool's price, at or better than the floor (USDC token0 -> price falls)
        uint256 st = usdcIs0 ? uint256(f) + startOff : uint256(f) - (startOff % (f / 2));
        pool.set(uint160(st), false);
        uint160 l = h.leg(address(pool), usdcIs0, usdcIn, floor);
        assertEq(l, Math.mulDiv(f, f, st));
        if (usdcIs0) assertLe(l, f, "beyond the floor, downward");
        else assertGe(l, f, "beyond the floor, upward");
    }

    /// No floor, or an unreadable / zero slot0: the floor's own limit (never the open ratio
    /// limit when a floor exists).
    function test_D104_legLimit_fallbacks() public {
        assertEq(h.leg(address(pool), true, 75e6, 0), MIN);
        assertEq(h.leg(address(pool), false, 75e6, 0), MAX);
        uint160 f = h.limit(true, 75e6, 4e8);
        pool.set(0, false);
        assertEq(h.leg(address(pool), true, 75e6, 4e8), f, "slot0 = 0");
        pool.set(f, true);
        assertEq(h.leg(address(pool), true, 75e6, 4e8), f, "slot0 reverts");
        assertEq(h.leg(address(0xdead), true, 75e6, 4e8), f, "no code");
        pool.set(f, false);
        assertEq(h.leg(address(pool), true, 75e6, 4e8), f, "start at the floor: limit = floor");
    }
}
