// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// Shared surface of the Redeemer (harvest conversion) and the YolkoMinter (mint
/// purchase): one pool check (D24), one registry view, one price-limit pair.
interface IStockRegistry {
    function allowedStocks(address stock)
        external
        view
        returns (bool allowed, uint8 tier, uint16 maxSlippageBps, uint128 maxClaimUSDC, address feed);
}

interface IAggregator {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IWETH {
    function deposit() external payable;
}

/// Aerodrome Slipstream (CL1 and CL2 share this surface).
interface ICLFactory {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
    function poolImplementation() external view returns (address);
}

interface ICLPool {
    function token0() external view returns (address);
    function tickSpacing() external view returns (int24);
    /// First word only (sqrtPriceX96); the rest differs between forks, read with staticcall.
    function slot0() external view returns (uint160 sqrtPriceX96);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

library CLMath {
    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    /// @notice D104: the floor's own price for an exact-input USDC -> stock leg (`minOut` per
    /// `usdcIn`), the base of legLimit; minOut 0 gives the ratio limit (unbounded).
    /// sqrtPriceX96 of token1/token0: USDC token0 -> sqrt(minOut / usdcIn), else
    /// sqrt(usdcIn / minOut), each in Q96 and rounded down; clamped to the ratio limits, which
    /// it also returns when the ratio does not fit (>= 2^64), as before D104.
    function floorLimit(bool usdcIs0, uint256 usdcIn, uint256 minOut) internal pure returns (uint160) {
        uint160 open = usdcIs0 ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE;
        (uint256 num, uint256 den) = usdcIs0 ? (minOut, usdcIn) : (usdcIn, minOut);
        if (num == 0 || den == 0 || num / den >= 1 << 64) return open;
        // num / den < 2^64, so num * 2^192 / den < 2^256: mulDiv cannot revert here.
        uint256 s = Math.sqrt(Math.mulDiv(num, 1 << 192, den));
        if (s <= MIN_SQRT_RATIO_PLUS_ONE) return MIN_SQRT_RATIO_PLUS_ONE;
        if (s >= MAX_SQRT_RATIO_MINUS_ONE) return MAX_SQRT_RATIO_MINUS_ONE;
        return uint160(s);
    }

    /// @notice D104: the price limit of a mint leg. The swap may end at
    /// floor^2 / start (sqrt prices): with uniform liquidity that is where the average price
    /// of the whole swap equals the floor, so a leg whose average clears the floor is never
    /// cut short (a limit at the floor's own price would stop it at its marginal price). The
    /// floor itself stays the callback's minOut check. A pool that cannot fill near the floor
    /// (one-sided, emptied, pushed) still stops after crossing only that band: a partial fill
    /// or, when the pool is already past the limit, a revert; either way the leg falls back.
    /// No floor (minOut 0), an unrepresentable ratio or an unreadable slot0: floorLimit.
    function legLimit(address pool, bool usdcIs0, uint256 usdcIn, uint256 minOut) internal view returns (uint160) {
        uint160 f = floorLimit(usdcIs0, usdcIn, minOut);
        if (f == MIN_SQRT_RATIO_PLUS_ONE || f == MAX_SQRT_RATIO_MINUS_ONE) return f;
        (bool ok, bytes memory r) = pool.staticcall(abi.encodeWithSelector(ICLPool.slot0.selector));
        if (!ok || r.length < 32) return f;
        uint256 start = uint160(uint256(bytes32(r)));
        if (start == 0) return f;
        uint256 l = Math.mulDiv(f, f, start);
        if (l <= MIN_SQRT_RATIO_PLUS_ONE) return MIN_SQRT_RATIO_PLUS_ONE;
        if (l >= MAX_SQRT_RATIO_MINUS_ONE) return MAX_SQRT_RATIO_MINUS_ONE;
        return uint160(l);
    }
}
