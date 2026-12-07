// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721, IPRBalance} from "../utils/Backed721Setup.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {MockCLPool} from "../utils/MockCL.sol";
import {MockB20} from "../utils/MockB20.sol";
import {DropController} from "../../src/DropController.sol";

/// D69/D70 YolkoMinter (plans (internal doc)
/// R-3, R-5, R-6, R-7, R-14 and d70-usdc-price-721-plan-2026-11-19.md Faz 1). Local
/// stack: mock CL pools at fixed prices (Backed721Setup), so every path's numbers are
/// exact; `_setStockPrice` moves the stock pool between mints.
contract YolkoMinterTest is Backed721Setup {
    address alice;
    uint256 aliceKey;
    address bob = makeAddr("bob");

    // At the mock prices: 1 stock = 150 USDC, 1 ETH = 3000 USDC; PRICE_USDC = 75 USDC.
    uint256 constant WEI_PER_TOKEN = 0.025 ether; // 75 USDC

    function setUp() public {
        _setUpStack();
        (alice, aliceKey) = makeAddrAndKey("alice");
    }

    // ------------------------------------------------------------ USDC path (D70: exact-input, fixed USDC)

    function test_usdc_mint_exactInput_paysFixedUsdc_booksPoolStock_splitsFee() public whenBuilt {
        address w = redeemer.walletOf(creator);
        usdcT.mint(alice, 1000e6);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectEmit(true, true, true, true, address(minter));
        emit YolkoMinter.StockMinted(drop, alice, alice, 1, 2, 1, 2 * PRICE_USDC, 2 * REWARD);
        YolkoMinter.Minted memory m =
            minter.mintWithUsdc{value: 2 * REWARD}(drop, 2, alice, _legs1(address(stockPool), MINT_GOT));
        vm.stopPrank();
        assertEq(m.firstTokenId, 1);
        assertEq(m.stockIn.length, 1);
        assertEq(m.stockIn[0], 2 * MINT_GOT);
        assertEq(m.fallbackMask, 0);
        assertEq(m.paid, 2 * PRICE_USDC);
        assertEq(usdcT.balanceOf(alice), 1000e6 - 2 * PRICE_USDC, "exactly priceUsdc * qty left");
        assertEq(I721(drop).ownerOf(1), alice);
        assertEq(I721(drop).ownerOf(2), alice);
        assertEq(stock.balanceOf(w), 2 * MINT_GOT, "the pool paid custody directly");
        assertEq(stock.balanceOf(address(redeemer)), 0, "R-1: nothing in the Redeemer");
        assertEq(redeemer.booked(creator, address(stock)), 2 * MINT_GOT);
        assertEq(redeemer.mintStockOf(drop, 1), MINT_BACKING);
        assertEq(redeemer.mintStockOf(drop, 2), MINT_BACKING);
        assertEq(redeemer.creatorStock(drop, address(stock)), 2 * MINT_CREATOR);
        assertEq(minter.minted(drop), 2);
        assertEq(usdcT.balanceOf(address(minter)), 0);
        // R-3 / D92: all of the fee to the Treasury's ProtocolRewards balance.
        assertEq(IPRBalance(pr).balanceOf(creator), 0, "no creator share of the fee");
        assertEq(IPRBalance(pr).balanceOf(treasury), 2 * REWARD);
        assertEq(address(minter).balance, 0);
    }

    /// D70 Activation Proof: the same drop, the pool moves between two mints. Each NFT
    /// keeps what its own mint bought; both paid the same USDC.
    function test_D70_twoMints_poolMoves_perTokenBacking() public whenBuilt {
        _mint(drop, alice, 1);
        _setStockPrice(1e8, 200e6); // stock now 200 USDC: fewer units per USDC
        stockFeed.set(200e8, 1, block.timestamp); // P35: the feed moved with it (else: fallback)
        _mint(drop, bob, 1);
        uint256 a = redeemer.mintStockOf(drop, 1);
        uint256 b = redeemer.mintStockOf(drop, 2);
        assertEq(a, MINT_BACKING);
        assertGt(b, 0);
        assertLt(b, a, "less stock bought, less backing");
        (address st, uint256 amt) = redeemer.backingOf(drop, 2);
        assertEq(st, address(stock));
        assertEq(amt, b);
        assertEq(redeemer.mintBackingOutstanding(drop, address(stock)), a + b);
        assertEq(usdcT.balanceOf(alice), 0);
        assertEq(usdcT.balanceOf(bob), 0);
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), redeemer.booked(creator, address(stock)));
    }

    /// Pre-Mortem 3: stockIn % qty != 0, the remainder goes to the creator, booked == wallet.
    function test_D70_remainder_toCreator_bookedEqualsWallet() public whenBuilt {
        _setStockPrice(1e8 + 1, 150e6); // odd price: neither slice divides by 3
        _mint(drop, alice, 3);
        uint256 got = stock.balanceOf(redeemer.walletOf(creator));
        uint256 stockIn = got;
        uint256 per = stockIn / 3;
        uint256 net = per * BACKING_BPS / 10_000; // P32: no mint R3
        assertTrue(stockIn % 3 != 0, "the case has a remainder");
        assertEq(redeemer.mintStockOf(drop, 1), net);
        assertEq(redeemer.mintStockOf(drop, 3), net);
        assertEq(
            redeemer.creatorStock(drop, address(stock)), 3 * (per - net) + stockIn % 3, "remainder on the creator"
        );
        assertEq(
            redeemer.mintBackingOutstanding(drop, address(stock)) + redeemer.creatorStock(drop, address(stock)), got
        );
        assertEq(redeemer.booked(creator, address(stock)), got);
        _mint(drop, bob, 1); // the next credit still passes the balance check
        assertEq(redeemer.booked(creator, address(stock)), stock.balanceOf(redeemer.walletOf(creator)));
    }

    /// I2: token ids of consecutive mints map to their own mint's backing.
    function test_D70_tokenIds_mapToTheirOwnMint() public whenBuilt {
        _mint(drop, alice, 2); // ids 1, 2
        _setStockPrice(1e8, 300e6);
        _mint(drop, bob, 3); // ids 3, 4, 5
        uint256 b = redeemer.mintStockOf(drop, 3);
        assertEq(redeemer.mintStockOf(drop, 1), MINT_BACKING);
        assertEq(redeemer.mintStockOf(drop, 2), MINT_BACKING);
        assertEq(redeemer.mintStockOf(drop, 4), b);
        assertEq(redeemer.mintStockOf(drop, 5), b);
        assertLt(b, MINT_BACKING);
        assertEq(redeemer.mintStockOf(drop, 6), 0, "not minted");
        assertEq(redeemer.mintStockOf(drop, 0), 0);
    }

    /// P12 (was: BelowMinOut reverts the mint): a leg below the caller's per-token floor
    /// falls back to USDC; the mint goes through and the token's backing waits as pendingUsdc.
    function test_D70_belowMinStockOut_fallsBackToUsdc() public whenBuilt {
        usdcT.mint(alice, 1000e6);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        uint256 each = uint256(PRICE_USDC) * BACKING_BPS / 10_000;
        vm.expectEmit(true, true, true, true, address(redeemer));
        emit Redeemer.MintBackingDeferred(drop, address(stock), 0, 1, PRICE_USDC, each);
        YolkoMinter.Minted memory m =
            minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs1(address(stockPool), MINT_GOT + 1));
        _assertFellBack(m, 1, PRICE_USDC);
        _assertMintDeferred(drop, 1, 1, 0);
        // A floor of max per token falls back the same way.
        uint256 acc = redeemer.accruedUsdc(drop);
        m = minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs1(address(stockPool), type(uint256).max));
        vm.stopPrank();
        _assertFellBack(m, 2, PRICE_USDC);
        _assertMintDeferred(drop, 2, 1, acc);
        assertEq(usdcT.balanceOf(alice), 1000e6 - 2 * PRICE_USDC, "paid in full");
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), 0, "no stock bought");
        assertEq(redeemer.booked(creator, address(stock)), 0);
        assertEq(usdcT.balanceOf(address(minter)), 0, "P15: the minter keeps no USDC");
    }

    /// P12 (was: PartialFill reverts the mint): a pool that cannot take the whole input
    /// (price limit, liquidity) falls back to USDC.
    function test_D70_usdc_partialFill_fallsBackToUsdc() public whenBuilt {
        stockPool.setOutCap(MINT_GOT / 2); // the mock scales the input down with the output
        usdcT.mint(alice, 1000e6);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        YolkoMinter.Minted memory m = minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs());
        vm.stopPrank();
        _assertFellBack(m, 1, PRICE_USDC);
        _assertMintDeferred(drop, 1, 1, 0);
        assertEq(I721(drop).ownerOf(1), alice);
        assertEq(usdcT.balanceOf(address(minter)), 0);
    }

    /// P12/P27 (was: reverts): a pool that pays nothing (dust price) fails the floor of
    /// one unit per token, so it never books a zero-backed NFT; the mint falls back to USDC.
    function test_D70_zeroStockOut_fallsBackToUsdc() public whenBuilt {
        _setStockPrice(1, 1e12);
        usdcT.mint(alice, 1000e6);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        YolkoMinter.Minted memory m = minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs());
        vm.stopPrank();
        _assertFellBack(m, 1, PRICE_USDC);
        _assertMintDeferred(drop, 1, 1, 0);
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), 0);
    }

    /// D70-b: the stock payment path is gone (no selector, no fallback).
    function test_D70b_noStockPath() public whenBuilt {
        stock.mint(alice, MINT_STOCK);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        stock.approve(address(minter), MINT_STOCK);
        (bool ok,) = address(minter).call{value: REWARD}(
            abi.encodeWithSignature("mintWithStock(address,uint256,address,address)", drop, 1, alice, address(0))
        );
        assertFalse(ok, "mintWithStock");
        YolkoMinter.Permit memory p;
        (ok,) = address(minter).call{value: REWARD}(
            abi.encodeWithSignature(
                "mintWithStockPermit(address,uint256,address,address,(uint256,uint256,uint8,bytes32,bytes32))",
                drop, 1, alice, address(0), p
            )
        );
        assertFalse(ok, "mintWithStockPermit");
        vm.stopPrank();
        assertEq(stock.balanceOf(alice), MINT_STOCK);
        assertEq(I721(drop).totalMinted(), 0);
    }

    // ------------------------------------------------------------ D92 fee / D94 free mint

    /// D92: paid mints on both paths: the Treasury gets all 777, nobody else anything.
    function test_D92_paidFee_allTreasury_bothPaths() public whenBuilt {
        _mintUsdcAs(alice, 1, alice);
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        minter.mintWithEth{value: REWARD + 0.5 ether}(drop, 1, bob, address(ethPool), _legs());
        assertEq(IPRBalance(pr).balanceOf(treasury), 2 * REWARD);
        assertEq(IPRBalance(pr).balanceOf(creator), 0);
        assertEq(redeemer.mintStockOf(drop, 1), MINT_BACKING);
        assertEq(redeemer.mintStockOf(drop, 2), MINT_BACKING, "ETH path: the same price stock");
        assertEq(address(minter).balance, 0);
        assertEq(usdcT.balanceOf(address(minter)), 0);
    }

    /// D94: a free drop. The fee alone mints, all of it to the Treasury; no swap, so the
    /// card has 0 backing and the creator gets nothing. ETH above the fee is refunded;
    /// the USDC path takes no USDC.
    function test_D94_freeMint_allTreasury_refund_noSwap() public whenBuilt {
        address dr = _freeDrop();
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        YolkoMinter.Minted memory m =
            minter.mintWithEth{value: REWARD + 0.5 ether}(dr, 1, alice, address(ethPool), _legs());
        assertEq(m.paid, 0);
        assertEq(alice.balance, 1 ether - REWARD, "everything above the fee refunded");
        assertEq(m.stockIn.length, 0, "D94: no group read");
        assertEq(m.fallbackMask, 0);
        assertEq(redeemer.mintStockOf(dr, m.firstTokenId), 0);
        assertEq(redeemer.pendingUsdc(dr, m.firstTokenId), 0);
        assertEq(redeemer.creatorStock(dr, address(stock)), 0);
        assertEq(redeemer.accruedUsdc(dr), 0);
        assertEq(IPRBalance(pr).balanceOf(creator), 0);
        assertEq(IPRBalance(pr).balanceOf(treasury), REWARD);
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        m = minter.mintWithUsdc{value: REWARD}(dr, 1, bob, _legs());
        assertEq(_sum(m.stockIn), 0);
        assertEq(IPRBalance(pr).balanceOf(treasury), 2 * REWARD);
        assertEq(address(minter).balance, 0);
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), 0);
    }

    /// D79: on a free drop the ETH path takes exactly the fee too (no budget needed).
    function test_D79_freeMint_exactFee_ok_belowFee_reverts() public whenBuilt {
        address dr = _freeDrop();
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        minter.mintWithEth{value: REWARD}(dr, 1, alice, address(ethPool), _legs());
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.WrongFee.selector, REWARD - 1, REWARD));
        minter.mintWithEth{value: REWARD - 1}(dr, 1, alice, address(ethPool), _legs());
        vm.stopPrank();
    }

    /// The ETH path's WETH/USDC pool must be canonical (it pays the price's USDC).
    function test_eth_wethUsdcPoolNotCanonical_reverts() public whenBuilt {
        MockCLPool fake = new MockCLPool(address(wethT), address(usdcT), 50, uint256(ETH_PRICE) / 100, 1e18);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PoolNotCanonical.selector, address(fake)));
        minter.mintWithEth{value: REWARD + 0.5 ether}(drop, 1, alice, address(fake), _legs());
    }

    function _freeDrop() internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 0;
        dr = _create(p);
    }

    function test_usdc_wrongFee_reverts() public whenBuilt {
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.WrongFee.selector, REWARD - 1, REWARD));
        minter.mintWithUsdc{value: REWARD - 1}(drop, 1, alice, _legs());
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.WrongFee.selector, REWARD + 1, REWARD));
        minter.mintWithUsdc{value: REWARD + 1}(drop, 1, alice, _legs());
        vm.stopPrank();
    }

    function test_usdc_permit_singleCall() public whenBuilt {
        usdcT.mint(alice, 100e6);
        vm.deal(alice, 1 ether);
        YolkoMinter.Permit memory p =
            _signPermit(address(usdcT), aliceKey, alice, PRICE_USDC, block.timestamp + 20 minutes);
        vm.prank(alice);
        YolkoMinter.Minted memory m =
            minter.mintWithUsdcPermit{value: REWARD}(drop, 1, alice, _legs1(address(stockPool), MINT_GOT), p);
        assertEq(m.stockIn[0], MINT_GOT);
        assertEq(I721(drop).ownerOf(1), alice);
        assertEq(usdcT.allowance(alice, address(minter)), 0, "permit for the exact amount");
    }

    /// R-7: a permit front-run by a third party still leaves the allowance; the mint works.
    function test_R7_frontRunPermit_doesNotBreakMint() public whenBuilt {
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        YolkoMinter.Permit memory p =
            _signPermit(address(usdcT), aliceKey, alice, PRICE_USDC, block.timestamp + 20 minutes);
        usdcT.permit(alice, address(minter), p.value, p.deadline, p.v, p.r, p.s); // griefer
        vm.prank(alice);
        minter.mintWithUsdcPermit{value: REWARD}(drop, 1, alice, _legs(), p);
        assertEq(I721(drop).ownerOf(1), alice);
    }

    /// R-5 / R-7: a third party holding the victim's permit or allowance cannot spend it:
    /// the payer is always msg.sender.
    // @matrix E-23
    function test_R5_thirdPartyCannotSpendVictimsPermitOrApproval() public whenBuilt {
        usdcT.mint(alice, PRICE_USDC);
        vm.prank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        YolkoMinter.Permit memory p =
            _signPermit(address(usdcT), aliceKey, alice, PRICE_USDC, block.timestamp + 20 minutes);
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        // The permit is checked against bob (msg.sender) and swallowed; the pull is from bob,
        // who gave the minter no allowance.
        vm.expectRevert(
            abi.encodeWithSignature(
                "ERC20InsufficientAllowance(address,uint256,uint256)", address(minter), uint256(0), uint256(PRICE_USDC)
            )
        );
        minter.mintWithUsdcPermit{value: REWARD}(drop, 1, bob, _legs(), p);
        assertEq(usdcT.balanceOf(alice), PRICE_USDC, "victim untouched");
        assertEq(usdcT.allowance(alice, address(minter)), PRICE_USDC, "victim allowance untouched");
        assertEq(usdcT.nonces(alice), 0, "victim permit unused");
        assertEq(I721(drop).totalMinted(), 0);
    }

    function test_usdc_nonCanonicalPool_reverts() public whenBuilt {
        MockCLPool fake = new MockCLPool(address(usdcT), address(stock), 10, 1e8, 150e6);
        stock.mint(address(fake), 1e12);
        usdcT.mint(alice, 1000e6);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PoolNotCanonical.selector, address(fake)));
        minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs1(address(fake), 0));
        // A canonical pool of another pair is rejected too.
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PoolNotCanonical.selector, address(ethPool)));
        minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs1(address(ethPool), 0));
        vm.stopPrank();
    }

    // ------------------------------------------------------------ ETH path (R-14, D70: outer exact-input)

    function test_eth_mint_nested_refundsUnusedBudget() public whenBuilt {
        address w = redeemer.walletOf(creator);
        vm.deal(alice, 10 ether);
        uint256 budget = 1 ether;
        vm.prank(alice);
        vm.expectEmit(true, true, true, true, address(minter));
        emit YolkoMinter.StockMinted(drop, alice, alice, 1, 2, 2, 2 * WEI_PER_TOKEN, 2 * REWARD);
        YolkoMinter.Minted memory m = minter.mintWithEth{value: 2 * REWARD + budget}(
            drop, 2, alice, address(ethPool), _legs1(address(stockPool), MINT_GOT)
        );
        assertEq(m.firstTokenId, 1);
        assertEq(m.stockIn[0], 2 * MINT_GOT);
        assertEq(m.fallbackMask, 0);
        assertEq(m.paid, 2 * WEI_PER_TOKEN);
        assertEq(alice.balance, 10 ether - 2 * REWARD - 2 * WEI_PER_TOKEN, "budget refunded");
        assertEq(stock.balanceOf(w), 2 * MINT_GOT);
        assertEq(redeemer.booked(creator, address(stock)), 2 * MINT_GOT);
        assertEq(redeemer.mintStockOf(drop, 2), MINT_BACKING);
        assertEq(address(minter).balance, 0);
        assertEq(wethT.balanceOf(address(minter)), 0);
        assertEq(usdcT.balanceOf(address(minter)), 0);
        assertEq(IPRBalance(pr).balanceOf(treasury), 2 * REWARD, "fee kept out of the budget");
    }

    /// P12 (was: BelowMinOut reverts with got and wei): on the ETH path a leg below the
    /// floor falls back too; the funding swap still spent exactly the price's wei.
    function test_eth_belowMinStockOut_fallsBackToUsdc() public whenBuilt {
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        YolkoMinter.Minted memory m = minter.mintWithEth{value: REWARD + 1 ether}(
            drop, 1, alice, address(ethPool), _legs1(address(stockPool), type(uint256).max)
        );
        _assertFellBack(m, 1, WEI_PER_TOKEN);
        _assertMintDeferred(drop, 1, 1, 0);
        assertEq(alice.balance, 10 ether - REWARD - WEI_PER_TOKEN, "budget above the price refunded");
        assertEq(usdcT.balanceOf(address(minter)), 0);
        assertEq(wethT.balanceOf(address(minter)), 0);
    }

    function test_eth_budgetTooSmall_reverts() public whenBuilt {
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverMaxIn.selector, WEI_PER_TOKEN, WEI_PER_TOKEN - 1));
        minter.mintWithEth{value: REWARD + WEI_PER_TOKEN - 1}(drop, 1, alice, address(ethPool), _legs());
    }

    function test_eth_onlyFee_reverts() public whenBuilt {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.WrongFee.selector, REWARD, REWARD));
        minter.mintWithEth{value: REWARD}(drop, 1, alice, address(ethPool), _legs());
    }

    /// P12 (was: PartialFill reverts): a stock pool that fills part of the leg falls back.
    function test_eth_partialFill_fallsBackToUsdc() public whenBuilt {
        stockPool.setOutCap(MINT_GOT / 2);
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        YolkoMinter.Minted memory m =
            minter.mintWithEth{value: REWARD + 1 ether}(drop, 1, alice, address(ethPool), _legs());
        _assertFellBack(m, 1, WEI_PER_TOKEN);
        _assertMintDeferred(drop, 1, 1, 0);
    }

    function test_eth_poolsMustBeCanonicalAndOfTheRightPair() public whenBuilt {
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PoolNotCanonical.selector, address(stockPool)));
        minter.mintWithEth{value: 1 ether}(drop, 1, alice, address(stockPool), _legs());
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PoolNotCanonical.selector, address(ethPool)));
        minter.mintWithEth{value: 1 ether}(drop, 1, alice, address(ethPool), _legs1(address(ethPool), 0));
        vm.stopPrank();
    }

    /// A refund the caller rejects reverts the whole mint (nothing is kept).
    function test_eth_refundRejected_reverts() public whenBuilt {
        NoReceive c = new NoReceive();
        vm.deal(address(c), 10 ether);
        vm.expectRevert(YolkoMinter.RefundFailed.selector);
        c.mint(minter, drop, address(ethPool), _legs(), 1 ether);
    }

    // ------------------------------------------------------------ callbacks (R-5, R-14)

    function test_callback_rejectsEveryoneButTheExpectedPool() public whenBuilt {
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(this)));
        minter.uniswapV3SwapCallback(1e6, -1e8, "");
        // A canonical pool calling outside a swap in flight is rejected too.
        vm.prank(address(stockPool));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(stockPool)));
        minter.uniswapV3SwapCallback(1e6, -1e8, "");
        vm.prank(address(ethPool));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(ethPool)));
        minter.uniswapV3SwapCallback(1e18, -1e6, "");
    }

    // ------------------------------------------------------------ sale limits (R-6)

    function test_R6_saleWindow_qty_perRecipientLimit() public whenBuilt {
        uint64 t0 = 1_900_000_000;
        uint64 start = t0 + 100;
        uint64 end = t0 + 200;
        vm.warp(t0);
        address dr = _dropWith(start, end, 2);
        bytes memory closed = abi.encodeWithSelector(YolkoMinter.SaleClosed.selector, start, end);
        _expectMintRevert(dr, 1, alice, closed);
        vm.warp(start);
        _expectMintRevert(dr, 0, alice, abi.encodeWithSelector(YolkoMinter.ZeroQuantity.selector));
        _mint(dr, alice, 2);
        _expectMintRevert(dr, 1, alice, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 3, 2));
        _mint(dr, bob, 1); // the limit is per recipient
        vm.warp(end); // end is exclusive (Zora semantics)
        _expectMintRevert(dr, 1, bob, closed);
    }

    function test_R6_unconfiguredDrop_reverts() public whenBuilt {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NoSale.selector, address(0xdead)));
        minter.mintWithUsdc{value: REWARD}(address(0xdead), 1, alice, _legs());
    }

    function test_configure_onlyControllerOnce() public whenBuilt {
        YolkoMinter.Sale memory s = minter.saleOf(drop);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotController.selector, address(this)));
        minter.configure(drop, s);
        vm.prank(address(controller));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.AlreadyConfigured.selector, drop));
        minter.configure(drop, s);
    }

    function test_editionSize_enforcedByDrop() public whenBuilt {
        address dr = _dropWithEdition(2);
        _mint(dr, alice, 2);
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        vm.expectRevert(YolkoDrop.SoldOut.selector);
        minter.mintWithUsdc{value: REWARD}(dr, 1, alice, _legs());
        vm.stopPrank();
    }

    // ------------------------------------------------------------ D91: the drop has no sale path

    // @matrix C-25
    function test_noDropSalePaths_publicPresaleAdminMint() public whenBuilt {
        vm.deal(alice, 1 ether);
        // Empty revert data = the drop has no such selector (a role check would carry an error).
        vm.startPrank(alice);
        _assertNoSelector(drop, REWARD, abi.encodeWithSignature("mintWithRewards(address,uint256,string,address)", alice, 1, "", address(0)), "mintWithRewards");
        _assertNoSelector(drop, REWARD, abi.encodeWithSignature("purchase(uint256)", 1), "purchase");
        _assertNoSelector(drop, REWARD, abi.encodeWithSignature("purchasePresale(uint256,uint256,uint256,bytes32[])", 1, 1, 0, new bytes32[](0)), "purchasePresale");
        _assertNoSelector(drop, 0, abi.encodeWithSignature("adminMint(address,uint256)", alice, 1), "adminMint");
        vm.stopPrank();
        vm.prank(creator);
        _assertNoSelector(drop, 0, abi.encodeWithSignature("adminMint(address,uint256)", creator, 1), "creator adminMint");
        assertEq(I721(drop).totalMinted(), 0);
        assertEq(drop.balance, 0);
    }

    function _assertNoSelector(address target, uint256 value, bytes memory data, string memory what) internal {
        (bool ok, bytes memory ret) = target.call{value: value}(data);
        assertFalse(ok, what);
        assertEq(ret.length, 0, string.concat(what, ": selector exists"));
    }

    /// minted == live + burned (Activation Proof 6 neighbour). D91: only a redeem burns.
    function test_mintedCounter_matchesSupplyPlusBurned() public whenBuilt {
        _mint(drop, alice, 3);
        vm.prank(alice);
        I721(drop).safeTransferFrom(alice, address(redeemer), 2);
        assertEq(minter.minted(drop), I721(drop).totalMinted());
        assertEq(I721(drop).balanceOf(alice) + 1, minter.minted(drop));
        assertEq(redeemer.collectionOf(drop).minted, 3);
    }

    // ------------------------------------------------------------ helpers

    function _mintUsdcAs(address who, uint256 q, address to) internal {
        usdcT.mint(who, PRICE_USDC * q);
        vm.deal(who, who.balance + REWARD * q);
        vm.startPrank(who);
        usdcT.approve(address(minter), PRICE_USDC * q);
        minter.mintWithUsdc{value: REWARD * q}(drop, q, to, _legs());
        vm.stopPrank();
    }

    function _expectMintRevert(address dr, uint256 q, address to, bytes memory err) internal {
        usdcT.mint(to, PRICE_USDC * (q + 1));
        vm.deal(to, to.balance + REWARD * (q + 1));
        vm.startPrank(to);
        usdcT.approve(address(minter), PRICE_USDC * (q + 1));
        vm.expectRevert(err);
        minter.mintWithUsdc{value: REWARD * q}(dr, q, to, _legs());
        vm.stopPrank();
    }

    function _dropWith(uint64 start, uint64 end, uint32 maxPer) internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.saleStart = start;
        p.duration = uint32(end - (start > block.timestamp ? start : uint64(block.timestamp)));
        p.maxPerAddress = maxPer;
        dr = _create(p);
    }

    function _dropWithEdition(uint64 n) internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.editionSize = n;
        dr = _create(p);
    }

    function _create(DropController.DropParams memory p) internal returns (address dr) {
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    /// P12: a single-stock mint whose one group fell back: no stock in, bit 0 set, paid in full.
    function _assertFellBack(YolkoMinter.Minted memory m, uint256 firstId, uint256 paid) internal pure {
        assertEq(m.firstTokenId, firstId);
        assertEq(m.fallbackMask, 1, "P12: group 0 fell back");
        assertEq(m.stockIn[0], 0);
        assertEq(m.paid, paid);
    }

    function _signPermit(address token, uint256 key, address owner, uint256 value, uint256 deadline)
        internal
        view
        returns (YolkoMinter.Permit memory p)
    {
        bytes32 typeHash =
            keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        bytes32 structHash =
            keccak256(abi.encode(typeHash, owner, address(minter), value, IPermitView(token).nonces(owner), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", IPermitView(token).DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        p = YolkoMinter.Permit(value, deadline, v, r, s);
    }
}

interface IPermitView {
    function nonces(address) external view returns (uint256);
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

contract NoReceive {
    function mint(YolkoMinter m, address drop, address ethPool, YolkoMinter.Legs memory legs, uint256 v) external {
        m.mintWithEth{value: v}(drop, 1, address(this), ethPool, legs);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
}
