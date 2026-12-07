// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface ISwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// Aerodrome Slipstream stand-in: a fixed-price pool with the CL swap surface
/// (exact-in for amountSpecified > 0, exact-out for < 0), paying out first and
/// checking its input balance after the callback, like the real pool. Price is
/// `num / den` raw token1 units per raw token0 unit. `outCap` > 0 caps the output
/// (a pool that runs out of liquidity: partial fill).
contract MockCLPool {
    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;
    uint256 public num;
    uint256 public den;
    uint256 public outCap;
    bool internal locked;

    constructor(address a, address b, int24 ts, uint256 num_, uint256 den_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        tickSpacing = ts;
        // Price given for (a, b) as b per a; flip when a is token1.
        (num, den) = a < b ? (num_, den_) : (den_, num_);
    }

    function setPrice(uint256 num_, uint256 den_) external {
        (num, den) = (num_, den_);
    }

    function setOutCap(uint256 cap) external {
        outCap = cap;
    }

    /// A pool that is not trading (market closed, paused): every swap reverts.
    bool public down;

    function setDown(bool d) external {
        down = d;
    }

    /// Opt-in: reject a price limit on the wrong side of the pool price ("SPL"), like a
    /// real CL pool. Off by default (YolkoMinter tests set limits near a floor).
    bool public strictLimit;
    /// A hostile pool: the callback asks for this much more than the swap's input.
    uint256 public overAsk;

    function setStrictLimit(bool s) external {
        strictLimit = s;
    }

    function setOverAsk(uint256 a) external {
        overAsk = a;
    }

    /// A pool calling `target`'s swap callback outside a swap (a stale-callback probe).
    function pokeCallback(address target, int256 amount0Delta, int256 amount1Delta) external {
        ISwapCallback(target).uniswapV3SwapCallback(amount0Delta, amount1Delta, "");
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        require(!down, "down");
        require(!locked, "LOK");
        if (strictLimit) {
            uint256 sqrtP = Math.sqrt(Math.mulDiv(num, 1 << 192, den)); // num/den = token1 per token0
            require(zeroForOne ? sqrtPriceLimitX96 < sqrtP : sqrtPriceLimitX96 > sqrtP, "SPL");
        }
        locked = true;
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 amountIn;
        uint256 amountOut;
        if (amountSpecified > 0) {
            amountIn = uint256(amountSpecified);
            amountOut = zeroForOne ? amountIn * num / den : amountIn * den / num;
        } else {
            amountOut = uint256(-amountSpecified);
            amountIn = zeroForOne ? _ceilDiv(amountOut * den, num) : _ceilDiv(amountOut * num, den);
        }
        if (outCap != 0 && amountOut > outCap) {
            // partial fill: scale the input down with the output
            amountIn = amountIn * outCap / amountOut;
            amountOut = outCap;
        }
        amountIn += overAsk;
        (amount0, amount1) =
            zeroForOne ? (int256(amountIn), -int256(amountOut)) : (-int256(amountOut), int256(amountIn));
        IERC20(tout).transfer(recipient, amountOut);
        uint256 before = IERC20(tin).balanceOf(address(this));
        ISwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IERC20(tin).balanceOf(address(this)) >= before + amountIn, "IIA");
        locked = false;
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }
}

contract MockCLFactory {
    mapping(address => mapping(address => mapping(int24 => address))) public getPool;

    function register(MockCLPool p) external {
        getPool[p.token0()][p.token1()][p.tickSpacing()] = address(p);
        getPool[p.token1()][p.token0()][p.tickSpacing()] = address(p);
    }
}

/// Chainlink aggregator stand-in (also the L2 sequencer uptime feed: answer 0 = up).
contract MockFeed {
    uint8 public decimals;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;

    constructor(uint8 d, int256 a) {
        decimals = d;
        answer = a;
        startedAt = 1;
        updatedAt = block.timestamp;
    }

    function set(int256 a, uint256 started, uint256 updated) external {
        (answer, startedAt, updatedAt) = (a, started, updated);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, startedAt, updatedAt, 1);
    }
}
