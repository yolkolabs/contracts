// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Backed721Setup, EthRejecter, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DropController} from "../../src/DropController.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {ISwapCallback, MockCLPool} from "../utils/MockCL.sol";

/// Test sprint F1.1 (S48 B/E rows): every error that no test expected by selector.
/// A converter failure inside harvestAndConvert is caught by the Redeemer and logged as
/// ConvertFailed(reason); the reason bytes are the selector proof (S48: shared selectors
/// such as PartialFill(uint256,uint256) are told apart by the call path, not the bytes).
contract ErrorSelectorsTest is Backed721Setup {
    address holder = makeAddr("holder");
    StockConverter cv;

    function setUp() public {
        _setUpStack();
        cv = StockConverter(redeemer.converter());
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1);
    }

    // ------------------------------------------------------------ StockConverter, via harvestAndConvert

    // @matrix B-63 E-06
    function test_converter_staleFeed_futureAndOld() public {
        uint256 pend = redeemer.pendingEth(drop, 1);
        stockFeed.set(STOCK_PRICE, 1, block.timestamp + 1); // a future updatedAt
        _expectConvertFail(abi.encodeWithSelector(StockConverter.StaleFeed.selector, address(stockFeed), block.timestamp + 1));
        stockFeed.set(STOCK_PRICE, 1, block.timestamp);
        ethFeed.set(ETH_PRICE, 1, block.timestamp + 1);
        _expectConvertFail(abi.encodeWithSelector(StockConverter.StaleFeed.selector, address(ethFeed), block.timestamp + 1));
        uint256 old = block.timestamp - cv.ETH_FEED_MAX_AGE() - 1; // ETH/USD older than an hour
        ethFeed.set(ETH_PRICE, 1, old);
        _expectConvertFail(abi.encodeWithSelector(StockConverter.StaleFeed.selector, address(ethFeed), old));
        assertEq(redeemer.pendingEth(drop, 1), pend, "backing still pending");
        assertEq(redeemer.royaltyStock(drop, 1), 0);
    }

    // @matrix B-64 E-06
    function test_converter_badFeedAnswer_zeroAndNegative() public {
        stockFeed.set(0, 1, block.timestamp);
        _expectConvertFail(abi.encodeWithSelector(StockConverter.BadFeedAnswer.selector, address(stockFeed)));
        stockFeed.set(-1, 1, block.timestamp);
        _expectConvertFail(abi.encodeWithSelector(StockConverter.BadFeedAnswer.selector, address(stockFeed)));
        stockFeed.set(STOCK_PRICE, 1, block.timestamp);
        ethFeed.set(0, 1, block.timestamp);
        _expectConvertFail(abi.encodeWithSelector(StockConverter.BadFeedAnswer.selector, address(ethFeed)));
        // stockFloor (the mint leg's floor) reverts the same way; the minter falls back (FeedFloor.t.sol)
        stockFeed.set(0, 1, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(StockConverter.BadFeedAnswer.selector, address(stockFeed)));
        cv.stockFloor(address(stock), 1e6);
        assertEq(redeemer.royaltyStock(drop, 1), 0);
    }

    // @matrix B-66 E-43
    /// OverClaimCap leaves the backing as ETH/USDC on the payee; redeem pays it as is.
    function test_converter_overClaimCap_thenRedeemPaysAsIs() public {
        usdcT.mint(redeemer.payeeOf(drop, 1), 300e6);
        redeemer.harvest(drop, 1);
        uint256 pendEth = redeemer.pendingEth(drop, 1);
        uint256 pendUsdc = redeemer.pendingUsdc(drop, 1);
        registry.setStock(address(stock), YolkoRegistry.StockConfig(true, 1, 100, 100e6, address(stockFeed)));
        uint256 usdcTotal = pendEth * 3000e6 / 1e18 + pendUsdc;
        assertGt(usdcTotal, 100e6);
        _expectConvertFail(abi.encodeWithSelector(StockConverter.OverClaimCap.selector, usdcTotal, uint256(100e6)));
        assertEq(redeemer.pendingEth(drop, 1), pendEth);
        assertEq(redeemer.pendingUsdc(drop, 1), pendUsdc);
        uint256 eth0 = holder.balance;
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(holder.balance - eth0, pendEth, "ETH backing paid as ETH");
        assertEq(usdcT.balanceOf(holder), pendUsdc, "USDC backing paid as USDC");
        assertEq(stock.balanceOf(holder), MINT_BACKING, "mint stock unaffected");
        assertEq(redeemer.pendingEth(drop, 1), 0);
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
    }

    // @matrix B-67 E-18
    function test_converter_badCallback_outsideASwap() public {
        vm.expectRevert(abi.encodeWithSelector(StockConverter.BadCallback.selector, address(this)));
        cv.uniswapV3SwapCallback(1, 0, "");
        // a canonical pool, but no swap of the converter is in flight
        vm.prank(address(stockPool));
        vm.expectRevert(abi.encodeWithSelector(StockConverter.BadCallback.selector, address(stockPool)));
        cv.uniswapV3SwapCallback(1, 0, "");
    }

    // @matrix B-68 E-18
    function test_converter_partialFill_stockLeg() public {
        uint256 pend = redeemer.pendingEth(drop, 1);
        stockPool.setOutCap(1); // the pool fills 1 raw stock unit and asks only for its share of the input
        uint256 usdcIn = pend * 3000e6 / 1e18;
        uint256 out = usdcIn * 1e8 / 150e6;
        _expectConvertFail(abi.encodeWithSelector(StockConverter.PartialFill.selector, usdcIn * 1 / out, usdcIn));
        assertEq(redeemer.pendingEth(drop, 1), pend, "the ETH leg was undone too (F36)");
        stockPool.setOutCap(0);
        assertGt(redeemer.harvestAndConvert(drop, 1, _route()), 0);
    }

    // ------------------------------------------------------------ YolkoMinter

    // @matrix B-11 E-15
    /// The ETH funding swap must deliver exactly priceUsdc × qty; a short fill reverts the mint.
    function test_minter_fundingPartialFill_reverts() public {
        ethPool.setOutCap(10e6);
        address m = makeAddr("eth-minter");
        vm.deal(m, 2 ether);
        uint256 supply0 = I721(drop).totalMinted();
        vm.prank(m);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PartialFill.selector, uint256(10e6), uint256(PRICE_USDC)));
        minter.mintWithEth{value: REWARD + 1 ether}(drop, 1, m, address(ethPool), _legs());
        assertEq(I721(drop).totalMinted(), supply0);
        assertEq(m.balance, 2 ether);
    }

    // @matrix B-25
    /// P15: a canonical pool that reports the exact output but sends extra USDC leaves the
    /// minter holding more than before; the mint reverts instead of keeping it.
    function test_minter_usdcDrift_reverts() public {
        BonusUsdcPool bp = new BonusUsdcPool(address(wethT), address(usdcT), 200, 5e6);
        cl2.register(MockCLPool(address(bp))); // register reads only token0/token1/tickSpacing
        usdcT.mint(address(bp), 1_000e6);
        uint256 before = usdcT.balanceOf(address(minter));
        address m = makeAddr("eth-minter");
        vm.deal(m, 2 ether);
        vm.prank(m);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.UsdcDrift.selector, before, before + 5e6));
        minter.mintWithEth{value: REWARD + 1 ether}(drop, 1, m, address(bp), _legs());
        assertEq(usdcT.balanceOf(address(minter)), before);
    }

    // ------------------------------------------------------------ Redeemer ETH sends

    // @matrix B-41 E-25
    function test_redeemer_withdrawClaimable_rejectingTo_reverts() public {
        EthRejecter h = new EthRejecter();
        _mint(drop, address(h), 1); // id 2
        _payRoyalty(drop, 2, 1 ether);
        h.send(drop, address(redeemer), 2);
        uint256 owed = redeemer.claimable(address(h));
        assertGt(owed, 0);
        address bad = address(new EthRejecter());
        vm.prank(address(h));
        vm.expectRevert(Redeemer.EthSendFailed.selector);
        redeemer.withdrawClaimable(payable(bad));
        assertEq(redeemer.claimable(address(h)), owed, "nothing lost on a failed send");
        address good = makeAddr("good-sink");
        vm.prank(address(h));
        assertEq(redeemer.withdrawClaimable(payable(good)), owed);
        assertEq(good.balance, owed);
        assertEq(redeemer.claimable(address(h)), 0);
    }

    // @matrix B-41 E-25
    /// S48 finding 3: flushFee is one transaction; a feeSink that rejects ETH reverts it,
    /// and the USDC R3 sent earlier in the call is undone with it (both stay owed).
    function test_redeemer_flushFee_feeSinkRejectsEth_revertsBoth() public {
        usdcT.mint(redeemer.payeeOf(drop, 1), 100e6);
        redeemer.harvest(drop, 1);
        uint256 eth = redeemer.feeOwed();
        uint256 usd = redeemer.feeOwedUsdc();
        assertGt(eth, 0);
        assertGt(usd, 0);
        vm.etch(feeSink, hex"5f5ffd"); // PUSH0 PUSH0 REVERT: rejects every call
        vm.expectRevert(Redeemer.EthSendFailed.selector);
        redeemer.flushFee();
        assertEq(redeemer.feeOwed(), eth);
        assertEq(redeemer.feeOwedUsdc(), usd);
        assertEq(usdcT.balanceOf(feeSink), 0, "the USDC transfer was undone");
        vm.etch(feeSink, "");
        assertEq(redeemer.flushFee(), eth);
        assertEq(feeSink.balance, eth);
        assertEq(usdcT.balanceOf(feeSink), usd);
    }

    // ------------------------------------------------------------ ZeroAddress

    // @matrix B-15
    function test_minter_constructor_zeroAddress() public {
        for (uint256 i; i < 8; i++) {
            address[8] memory a;
            for (uint256 j; j < 8; j++) {
                a[j] = i == j ? address(0) : address(uint160(0x1000 + j));
            }
            vm.expectRevert(YolkoMinter.ZeroAddress.selector);
            new YolkoMinter(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
        }
    }

    // @matrix B-77
    function test_controller_constructor_zeroAddress() public {
        address x = address(0x1001);
        vm.expectRevert(DropController.ZeroAddress.selector);
        new DropController(address(0), x, x);
        vm.expectRevert(DropController.ZeroAddress.selector);
        new DropController(x, address(0), x);
        vm.expectRevert(DropController.ZeroAddress.selector);
        new DropController(x, x, address(0));
    }

    // @matrix B-85
    function test_drop_zeroAddress_constructorInitializeSetOwner() public {
        address x = address(0x1001);
        bytes32 h = keccak256("init");
        vm.expectRevert(YolkoDrop.ZeroAddress.selector);
        new YolkoDrop(address(0), x, x, h);
        vm.expectRevert(YolkoDrop.ZeroAddress.selector);
        new YolkoDrop(x, address(0), x, h);
        vm.expectRevert(YolkoDrop.ZeroAddress.selector);
        new YolkoDrop(x, x, address(0), h);
        vm.expectRevert(YolkoDrop.ZeroAddress.selector);
        new YolkoDrop(x, x, x, bytes32(0));
        // initialize(owner = 0): a clone of an impl whose controller is this test
        address clone = Clones.clone(address(new YolkoDrop(address(this), x, x, h)));
        vm.expectRevert(YolkoDrop.ZeroAddress.selector);
        YolkoDrop(clone).initialize("n", "s", "ipfs://b/", "ipfs://c", 10, 500, address(0), 0);
        // setOwner(0) through the real controller, by the creator
        vm.prank(creator);
        vm.expectRevert(YolkoDrop.ZeroAddress.selector);
        controller.setOwner(drop, address(0));
        assertEq(YolkoDrop(drop).owner(), creator);
    }

    // @matrix B-92
    function test_registry_zeroAddress() public {
        vm.expectRevert(YolkoRegistry.ZeroAddress.selector);
        registry.setMinter(address(0));
        vm.expectRevert(YolkoRegistry.ZeroAddress.selector);
        registry.setStock(address(0), YolkoRegistry.StockConfig(true, 1, 100, 1e6, address(stockFeed)));
    }

    // ------------------------------------------------------------ helpers

    function _expectConvertFail(bytes memory reason) internal {
        vm.recordLogs();
        assertEq(redeemer.harvestAndConvert(drop, 1, _route()), 0, "no stock out");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == Redeemer.ConvertFailed.selector) {
                seen = true;
                assertEq(abi.decode(logs[i].data, (bytes)), reason, "reason");
            }
        }
        assertTrue(seen, "ConvertFailed emitted");
    }
}

/// A WETH/USDC pool for exact-output swaps at 3000 USDC/ETH that reports the asked
/// output but transfers `bonus` USDC more (a malicious or buggy pool, P15).
contract BonusUsdcPool {
    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;
    address immutable usdc;
    uint256 immutable bonus;

    constructor(address weth, address usdc_, int24 ts, uint256 bonus_) {
        (token0, token1) = weth < usdc_ ? (weth, usdc_) : (usdc_, weth);
        tickSpacing = ts;
        usdc = usdc_;
        bonus = bonus_;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        require(amountSpecified < 0, "exact-out only");
        uint256 out = uint256(-amountSpecified);
        uint256 inWeth = out * 1e18 / 3000e6 + 1;
        (amount0, amount1) = zeroForOne ? (int256(inWeth), -int256(out)) : (-int256(out), int256(inWeth));
        IERC20(usdc).transfer(recipient, out + bonus);
        ISwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
    }
}
