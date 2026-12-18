// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {ICLPool, CLMath} from "./interfaces/IStockSwap.sol";
import {CLPools} from "./lib/CLPools.sol";

interface IBuybackConverterView {
    function usdc() external view returns (address);
    function weth() external view returns (address);
    function clFactory1() external view returns (address);
    function clFactory2() external view returns (address);
    function poolImpl1() external view returns (address);
    function poolImpl2() external view returns (address);
}

/// Minimal Uniswap v4 surface (PoolManager, Currency = address, BalanceDelta = int256).
struct BuybackPoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct BuybackSwapParams {
    bool zeroForOne;
    int256 amountSpecified; // < 0: exact input
    uint160 sqrtPriceLimitX96;
}

interface IBuybackPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(BuybackPoolKey memory key, BuybackSwapParams memory params, bytes calldata hookData)
        external
        returns (int256);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// @notice D112 YOLKO buyback & burn. Receives USDC by plain transfer (the 1% marketplace fee
/// and the royalty R3 the Treasury Safe forwards); the keeper spends it, at most 1,000 USDC a
/// call (K9) and never without a minOut, on a fixed route USDC -> WETH (CL1 ts100) -> YOLKO
/// (Uniswap v4 hook pool), and the YOLKO goes straight to 0x...dEaD (YOLKO has no burn, S90).
/// The route is the YOLKO leg of the arena's DuelPayoutRouter, inlined: every hop is
/// exact-input, the WETH is used up and nothing of a call stays here.
/// At most one buyback an hour and never after the keeper's deadline (S96: a stolen keeper key
/// could otherwise spend the whole balance in one block into its own sandwich).
/// The owner (Treasury Safe) sets the keeper and may sweep any token, USDC included (K10).
/// @custom:website https://yolko.xyz
contract YolkoBuyback is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// K9: one buyback spends at most 1,000 USDC (S95 §A6: ~4.3% price impact on the YOLKO pool).
    uint256 public constant MAX_PER_CALL = 1_000e6;
    /// S96: the shortest gap between two buybacks (K9's same-day parts still fit: 24 a day).
    uint256 public constant MIN_INTERVAL = 1 hours;

    uint160 internal constant V4_MIN_SQRT_PRICE_PLUS_ONE = 4295128740;
    uint160 internal constant V4_MAX_SQRT_PRICE_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    address public immutable usdc;
    address public immutable weth;
    address public immutable ethPool; // USDC/WETH, CL1 ts100
    address public immutable poolManager; // Uniswap v4
    address public immutable yolko;
    address public immutable yolkoHook;
    uint24 public immutable yolkoFee;
    int24 public immutable yolkoTickSpacing;

    address public keeper;
    /// Time of the last successful buyback (0: none yet); shares the keeper's slot.
    uint64 public lastBuybackAt;
    /// Running totals of every successful buyback (the indexer API reads these, no log scan).
    uint256 public totalUsdcSpent;
    uint256 public totalYolkoBurned;

    bool transient _v4Active;
    address transient _swapPool;
    uint256 transient _swapAmountIn;

    event Buyback(uint256 usdcIn, uint256 yolkoOut);
    event KeeperSet(address keeper);
    event Swept(address indexed token, address indexed to, uint256 amount);

    error NotKeeper();
    error ZeroAddress();
    error BadMinOut();
    error Expired(uint256 deadline);
    error TooSoon(uint256 nextAt);
    error BuybackTooLarge(uint256 usdcIn);
    error InsufficientUsdc(uint256 usdcIn, uint256 balance);
    error BelowMinOut(uint256 out, uint256 minOut);
    error BadCallback(address caller);
    error PartialFill(uint256 paid, uint256 expected);
    error Residue(address token);
    error BadConfig();
    error RenounceDisabled();

    constructor(
        address owner_,
        address keeper_,
        address converter_,
        address ethPool_,
        address poolManager_,
        address yolko_,
        address yolkoHook_,
        uint24 yolkoFee_,
        int24 yolkoTickSpacing_
    ) Ownable(owner_) {
        if (keeper_ == address(0)) revert ZeroAddress();
        IBuybackConverterView c = IBuybackConverterView(converter_);
        usdc = c.usdc();
        weth = c.weth();
        if (poolManager_.code.length == 0 || yolko_ == address(0) || yolko_ == weth || yolko_ == usdc) {
            revert BadConfig();
        }
        CLPools.check(ethPool_, usdc, weth, c.clFactory1(), c.poolImpl1(), c.clFactory2(), c.poolImpl2());
        ethPool = ethPool_;
        poolManager = poolManager_;
        yolko = yolko_;
        yolkoHook = yolkoHook_;
        yolkoFee = yolkoFee_;
        yolkoTickSpacing = yolkoTickSpacing_;
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    // ------------------------------------------------------------------ keeper

    /// Spends exactly `usdcIn` of this contract's USDC on YOLKO sent to DEAD; reverts unless
    /// DEAD's YOLKO balance grows by at least `minOut` (> 0), at or before `deadline`, and at
    /// least MIN_INTERVAL after the last successful buyback.
    function buybackAndBurn(uint256 usdcIn, uint256 minOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 out)
    {
        if (msg.sender != keeper) revert NotKeeper();
        if (block.timestamp > deadline) revert Expired(deadline);
        uint256 last = lastBuybackAt;
        if (last != 0 && block.timestamp < last + MIN_INTERVAL) revert TooSoon(last + MIN_INTERVAL);
        if (minOut == 0) revert BadMinOut();
        if (usdcIn == 0 || usdcIn > MAX_PER_CALL) revert BuybackTooLarge(usdcIn);
        uint256 usdc0 = IERC20(usdc).balanceOf(address(this));
        if (usdcIn > usdc0) revert InsufficientUsdc(usdcIn, usdc0);
        uint256 weth0 = IERC20(weth).balanceOf(address(this));
        uint256 yolko0 = IERC20(yolko).balanceOf(address(this));

        uint256 wethIn = _clSwap(usdcIn);
        uint256 before = IERC20(yolko).balanceOf(DEAD);
        _v4Active = true;
        IBuybackPoolManager(poolManager).unlock(abi.encode(wethIn));
        _v4Active = false;
        out = IERC20(yolko).balanceOf(DEAD) - before;

        if (out < minOut) revert BelowMinOut(out, minOut);
        if (IERC20(usdc).balanceOf(address(this)) != usdc0 - usdcIn) revert Residue(usdc);
        if (IERC20(weth).balanceOf(address(this)) != weth0) revert Residue(weth);
        if (IERC20(yolko).balanceOf(address(this)) != yolko0) revert Residue(yolko);
        lastBuybackAt = uint64(block.timestamp);
        totalUsdcSpent += usdcIn;
        totalYolkoBurned += out;
        emit Buyback(usdcIn, out);
    }

    // ------------------------------------------------------------------ owner (Treasury Safe)

    /// address(0) stops buybacks until a new keeper is set.
    function setKeeper(address k) external onlyOwner {
        keeper = k;
        emit KeeperSet(k);
    }

    /// K10: recovery of any token, USDC included, to any address but this one.
    function sweep(address token, address to) external onlyOwner nonReentrant {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        uint256 amount = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(to, amount);
        emit Swept(token, to, amount);
    }

    /// Without an owner nobody could change the keeper or recover funds.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ------------------------------------------------------------------ v4

    /// PoolManager only, and only inside our own `unlock`: exact-input WETH -> YOLKO, pay, take to DEAD.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != poolManager || !_v4Active) revert BadCallback(msg.sender);
        _v4Active = false;
        uint256 wethIn = abi.decode(data, (uint256));
        bool wethIs0 = weth < yolko;
        BuybackPoolKey memory key = BuybackPoolKey({
            currency0: wethIs0 ? weth : yolko,
            currency1: wethIs0 ? yolko : weth,
            fee: yolkoFee,
            tickSpacing: yolkoTickSpacing,
            hooks: yolkoHook
        });
        int256 delta = IBuybackPoolManager(poolManager).swap(
            key,
            BuybackSwapParams({
                zeroForOne: wethIs0,
                amountSpecified: -int256(wethIn),
                sqrtPriceLimitX96: wethIs0 ? V4_MIN_SQRT_PRICE_PLUS_ONE : V4_MAX_SQRT_PRICE_MINUS_ONE
            }),
            ""
        );
        int128 d0 = int128(delta >> 128);
        int128 d1 = int128(delta);
        (int128 dIn, int128 dOut) = wethIs0 ? (d0, d1) : (d1, d0);
        uint256 paid = dIn < 0 ? uint256(uint128(-dIn)) : 0;
        if (paid != wethIn) revert PartialFill(paid, wethIn);
        if (dOut <= 0) revert BelowMinOut(0, 1);
        IBuybackPoolManager(poolManager).sync(weth);
        IERC20(weth).safeTransfer(poolManager, wethIn);
        IBuybackPoolManager(poolManager).settle();
        IBuybackPoolManager(poolManager).take(yolko, DEAD, uint256(uint128(dOut)));
        return "";
    }

    // ------------------------------------------------------------------ Slipstream

    /// Only `ethPool`, once, inside `_clSwap`, for exactly the USDC it was asked to swap.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address p = _swapPool;
        if (msg.sender != p || p == address(0)) revert BadCallback(msg.sender);
        _swapPool = address(0);
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta > 0 ? amount1Delta : int256(0));
        if (owed != _swapAmountIn) revert PartialFill(owed, _swapAmountIn);
        IERC20(usdc).safeTransfer(msg.sender, owed);
    }

    /// Exact-input USDC -> WETH on `ethPool`, WETH to this contract; output measured as a balance difference.
    function _clSwap(uint256 usdcIn) internal returns (uint256 wethOut) {
        uint256 before = IERC20(weth).balanceOf(address(this));
        _swapPool = ethPool;
        _swapAmountIn = usdcIn;
        bool zeroForOne = usdc < weth;
        ICLPool(ethPool).swap(
            address(this),
            zeroForOne,
            int256(usdcIn),
            zeroForOne ? CLMath.MIN_SQRT_RATIO_PLUS_ONE : CLMath.MAX_SQRT_RATIO_MINUS_ONE,
            ""
        );
        if (_swapPool != address(0)) revert BadCallback(ethPool); // the callback never ran
        wethOut = IERC20(weth).balanceOf(address(this)) - before;
    }
}
