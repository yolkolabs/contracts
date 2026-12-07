// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStockRegistry, IAggregator, ICLPool, IWETH, CLMath} from "./interfaces/IStockSwap.sol";
import {CLPools} from "./lib/CLPools.sol";

/// @notice P24 (D99 plan rev 3): the Redeemer's swap and feed code, moved out so the
/// Redeemer fits under EIP-170 with multi-stock ledgers. Stateless and ownerless; built
/// by the Redeemer's constructor (`redeemer` = its deployer) and callable only by it.
///
/// `convert` turns ETH (msg.value) and USDC (already transferred here by the Redeemer)
/// into `stock`, paid to `to` (the creator's custody wallet), with the checks of the old
/// `Redeemer.convertLeg` in the same order: sequencer (AUD-04), registry feed (CR-13),
/// `maxClaimUSDC`, ETH -> USDC bounded by ETH/USD (D24, A19), USDC -> stock bounded by
/// the stock feed and the caller's floor (D16, D24). Both swaps are exact-input, so
/// nothing stays here. The Redeemer measures the stock that reached `to` itself and does
/// not trust the return value. Any revert undoes the Redeemer's leg (F36).
/// @custom:website https://yolko.xyz
contract StockConverter {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;
    uint256 public constant ETH_FEED_MAX_AGE = 3600; // D24, A19: longest ETH/USD gap 1.230 s in 7 days
    uint256 public constant STOCK_FEED_MAX_AGE = 26 hours; // D16
    uint16 public constant ETH_SLIPPAGE_MIN_BPS = 50; // D39 (AUD-06)
    uint16 public constant ETH_SLIPPAGE_MAX_BPS = 300;
    uint256 public constant SEQUENCER_GRACE = 3600; // D39 (AUD-04): feeds settle after a restart
    uint16 public constant STALE_FLOOR_BPS = 500; // P39: mint-leg floor on a stale feed (= registry cap, D38)
    uint8 internal constant STOCK_DECIMALS = 8; // B20, enforced by the registry at setStock
    uint8 internal constant USDC_DECIMALS = 6;
    uint8 internal constant WETH_DECIMALS = 18;

    address public immutable redeemer;
    address public immutable registry;
    address public immutable weth;
    address public immutable usdc;
    address public immutable ethUsdFeed;
    address public immutable clFactory1;
    address public immutable clFactory2;
    address public immutable poolImpl1; // P29
    address public immutable poolImpl2;
    address public immutable sequencerFeed;
    uint16 public immutable ethMaxSlippageBps;

    /// The pool whose swap callback this contract is currently expecting, and what it owes it.
    address transient _swapPool;
    address transient _swapTokenIn;
    uint256 transient _swapAmountIn;

    error NotRedeemer(address caller);
    error BadRate();
    error NoSequencerFeed();
    error StockNotAllowed(address stock);
    error PoolNotCanonical(address pool);
    error StaleFeed(address feed, uint256 updatedAt);
    error BadFeedAnswer(address feed);
    error BelowMinOut(uint256 out, uint256 minOut);
    error OverClaimCap(uint256 usdc, uint256 cap);
    error BadCallback(address caller);
    error PartialFill(uint256 paid, uint256 expected);
    error SequencerDown();
    error SequencerGrace(uint256 startedAt);

    constructor(
        address registry_,
        address weth_,
        address usdc_,
        address ethUsdFeed_,
        address clFactory1_,
        address clFactory2_,
        address sequencerFeed_,
        uint16 ethMaxSlippageBps_
    ) {
        if (ethMaxSlippageBps_ < ETH_SLIPPAGE_MIN_BPS || ethMaxSlippageBps_ > ETH_SLIPPAGE_MAX_BPS) revert BadRate();
        if (sequencerFeed_ == address(0)) revert NoSequencerFeed();
        redeemer = msg.sender;
        registry = registry_;
        weth = weth_;
        usdc = usdc_;
        ethUsdFeed = ethUsdFeed_;
        clFactory1 = clFactory1_;
        clFactory2 = clFactory2_;
        poolImpl1 = CLPools.implOf(clFactory1_);
        poolImpl2 = CLPools.implOf(clFactory2_);
        sequencerFeed = sequencerFeed_;
        ethMaxSlippageBps = ethMaxSlippageBps_;
    }

    /// @notice Redeemer only. `usdcIn` USDC is already here; msg.value is the ETH leg.
    function convert(address stock, uint256 usdcIn, address to, address ethUsdcPool, address stockPool, uint256 minStockOut)
        external
        payable
        returns (uint256 stockOut)
    {
        if (msg.sender != redeemer) revert NotRedeemer(msg.sender);
        _checkSequencer();
        Limits memory l = _limits(stock);
        uint256 usdcTotal = usdcIn;
        if (msg.value != 0) {
            _checkPool(ethUsdcPool, weth, usdc);
            usdcTotal += _ethToUsdc(ethUsdcPool, msg.value);
        }
        if (usdcTotal > l.maxClaimUSDC) revert OverClaimCap(usdcTotal, l.maxClaimUSDC);
        _checkPool(stockPool, usdc, stock);
        stockOut = _usdcToStock(l, stock, usdcTotal, stockPool, minStockOut, to);
    }

    struct Limits {
        uint16 maxSlippageBps;
        uint128 maxClaimUSDC;
        address feed;
    }

    /// @dev CR-13 (K1, user 2026-11-20): delisting only stops new drops (`register`); an
    /// existing drop keeps converting with the stored feed and limits. A cleared feed is
    /// the brake: the leg fails and the backing waits on the payee.
    function _limits(address stock) internal view returns (Limits memory l) {
        (,, l.maxSlippageBps, l.maxClaimUSDC, l.feed) = IStockRegistry(registry).allowedStocks(stock);
        if (l.feed == address(0)) revert StockNotAllowed(stock);
    }

    /// @notice P35/P38–P40 (F1b, MM-1): the least stock `usdcIn` USDC must buy on a
    /// YolkoMinter mint leg; a leg below it falls back to USDC. The same formula as
    /// `convert`'s feed bound. Fresh stock feed and sequencer up: the registry's
    /// maxSlippageBps. Older than STOCK_FEED_MAX_AGE, or sequencer down/in grace: the last
    /// answer at STALE_FLOOR_BPS, with no age limit (P39). Reverts (the minter falls
    /// back) on a cleared feed, an answer <= 0, a future updatedAt or an unreadable feed.
    function stockFloor(address stock, uint256 usdcIn) external view returns (uint256) {
        Limits memory l = _limits(stock);
        (uint256 answer, uint8 dec, uint256 age) = _answer(l.feed);
        uint256 bps = age <= STOCK_FEED_MAX_AGE && _sequencerUp() ? l.maxSlippageBps : STALE_FLOOR_BPS;
        return _floor(usdcIn, answer, dec, bps);
    }

    /// @dev stock(8) = usdc(6) * 10^(8 + fd - 6) / answer(fd), less `bps`.
    function _floor(uint256 usdcIn, uint256 answer, uint8 dec, uint256 bps) internal pure returns (uint256) {
        return usdcIn * 10 ** (STOCK_DECIMALS + dec - USDC_DECIMALS) / answer * (BPS - bps) / BPS;
    }

    /// @dev Bounded by the stock feed (= price per whole token, multiplier included,
    /// PRD §5.3) and the caller's floor.
    function _usdcToStock(
        Limits memory l,
        address stock,
        uint256 usdcIn,
        address pool,
        uint256 minStockOut,
        address to
    ) internal returns (uint256 stockOut) {
        (uint256 stockUsd, uint8 sfd) = _price(l.feed, STOCK_FEED_MAX_AGE);
        uint256 minStock = _floor(usdcIn, stockUsd, sfd, l.maxSlippageBps);
        if (minStockOut > minStock) minStock = minStockOut;
        stockOut = _swapExactIn(pool, usdc, stock, usdcIn, to);
        _atLeast(stockOut, minStock);
    }

    /// @dev Slipstream / UniswapV3 swap callback. Only the pool `_swapExactIn` is
    /// calling may be paid, and only the exact input it was asked to swap.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        if (msg.sender != _swapPool || msg.sender == address(0)) revert BadCallback(msg.sender);
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        if (owed != _swapAmountIn) revert PartialFill(owed, _swapAmountIn);
        IERC20(_swapTokenIn).safeTransfer(msg.sender, owed);
    }

    /// @dev Bounded by ETH/USD: usdc(6) = wei(18) * answer(fd) / 10^(18 + fd - 6).
    function _ethToUsdc(address pool, uint256 ethIn) internal returns (uint256 usdcOut) {
        (uint256 ethUsd, uint8 efd) = _price(ethUsdFeed, ETH_FEED_MAX_AGE);
        uint256 usdcFair = ethIn * ethUsd / 10 ** (WETH_DECIMALS + efd - USDC_DECIMALS);
        IWETH(weth).deposit{value: ethIn}();
        usdcOut = _swapExactIn(pool, weth, usdc, ethIn, address(this));
        _atLeast(usdcOut, usdcFair * (BPS - ethMaxSlippageBps) / BPS);
    }

    function _checkPool(address pool, address a, address b) internal view {
        CLPools.check(pool, a, b, clFactory1, poolImpl1, clFactory2, poolImpl2);
    }

    function _price(address feed, uint256 maxAge) internal view returns (uint256 answer, uint8 dec) {
        uint256 age;
        (answer, dec, age) = _answer(feed);
        if (age > maxAge) revert StaleFeed(feed, block.timestamp - age);
    }

    /// @dev The last answer (> 0) and its age; a future updatedAt reverts.
    function _answer(address feed) internal view returns (uint256 answer, uint8 dec, uint256 age) {
        (, int256 a,, uint256 updatedAt,) = IAggregator(feed).latestRoundData();
        if (a <= 0) revert BadFeedAnswer(feed);
        if (updatedAt > block.timestamp) revert StaleFeed(feed, updatedAt);
        dec = IAggregator(feed).decimals();
        answer = uint256(a);
        age = block.timestamp - updatedAt;
    }

    /// @dev AUD-04: no swap while the Base sequencer is down or within SEQUENCER_GRACE of
    /// coming back (stale feeds, queued L1 transactions). A codeless or reverting feed
    /// also reverts.
    function _checkSequencer() internal view {
        (, int256 answer, uint256 startedAt,,) = IAggregator(sequencerFeed).latestRoundData();
        if (answer != 0) revert SequencerDown();
        if (!_upLongEnough(startedAt)) revert SequencerGrace(startedAt);
    }

    /// @dev P39: as _checkSequencer, as a bool (a reverting feed still reverts).
    function _sequencerUp() internal view returns (bool) {
        (, int256 answer, uint256 startedAt,,) = IAggregator(sequencerFeed).latestRoundData();
        return answer == 0 && _upLongEnough(startedAt);
    }

    function _upLongEnough(uint256 startedAt) internal view returns (bool) {
        return startedAt != 0 && startedAt <= block.timestamp && block.timestamp - startedAt >= SEQUENCER_GRACE;
    }

    function _atLeast(uint256 out, uint256 minOut) internal pure {
        if (out < minOut || out == 0) revert BelowMinOut(out, minOut);
    }

    /// @dev Exact-input swap on a verified CL pool; output read as `to`'s balance
    /// difference. P30: direction from address order.
    function _swapExactIn(address pool, address tokenIn, address tokenOut, uint256 amountIn, address to)
        internal
        returns (uint256 out)
    {
        bool zeroForOne = tokenIn < tokenOut;
        uint256 before = IERC20(tokenOut).balanceOf(to);
        _swapPool = pool;
        _swapTokenIn = tokenIn;
        _swapAmountIn = amountIn;
        ICLPool(pool).swap(
            to, zeroForOne, int256(amountIn), zeroForOne ? CLMath.MIN_SQRT_RATIO_PLUS_ONE : CLMath.MAX_SQRT_RATIO_MINUS_ONE, ""
        );
        _swapPool = address(0);
        out = IERC20(tokenOut).balanceOf(to) - before;
    }
}
