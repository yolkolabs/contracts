// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Backed721Setup, EthRejecter, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {RedeemerWallet} from "../../src/RedeemerWallet.sol";
import {MockCLPool} from "../utils/MockCL.sol";
import {RoyaltySplitCases} from "./RoyaltySplitCases.sol";

/// D69 Redeemer: stock ledger, stock redeem, royalty harvest + conversion (plan
/// (internal doc), R-1, R-2, R-8, R-9,
/// R-10). Scenario names keep the earlier fix tags (D27, D33, D35, D37, F31, F36,
/// AUD-01..04) so a stale invariant stays greppable.
contract RedeemerStockTest is Backed721Setup {
    address holder = makeAddr("holder");
    address other = makeAddr("other");

    function setUp() public {
        _setUpStack();
    }

    /// A register() stand-in wired like a real drop of `creator` (see FakeDrop).
    function _fakeDrop() internal returns (address) {
        return address(
            new FakeDrop(redeemer.walletOf(creator), address(redeemer), address(minter), redeemer.walletInitCodeHash())
        );
    }

    // ------------------------------------------------------------ register / credit

    function test_register_onlyController() public whenBuilt {
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotController.selector, address(this)));
        redeemer.register(drop, creator, PRICE_USDC, 5000, 5000, 100, _one(address(stock)));
    }

    function test_register_rejectsBadRatesPriceAndTwice() public whenBuilt {
        vm.startPrank(address(controller));
        vm.expectRevert(Redeemer.BadRate.selector);
        redeemer.register(makeAddr("d1"), creator, PRICE_USDC, 10_001, 0, 100, _one(address(stock)));
        vm.expectRevert(Redeemer.BadRate.selector);
        redeemer.register(makeAddr("d1"), creator, PRICE_USDC, 0, 0, 1001, _one(address(stock))); // D78 royalty cap
        vm.expectRevert(Redeemer.AlreadyRegistered.selector);
        redeemer.register(drop, creator, PRICE_USDC, 5000, 5000, 100, _one(address(stock)));
        vm.stopPrank();
    }

    /// D78: the royalty cap itself registers; D79: a free drop (price 0) registers.
    function test_D78_D79_register_capsAndFree() public whenBuilt {
        address fd = _fakeDrop();
        vm.prank(address(controller));
        redeemer.register(fd, creator, 0, 5000, 5000, 1000, _one(address(stock)));
        Redeemer.Collection memory c = redeemer.collectionOf(fd);
        assertEq(c.priceUsdc, 0);
        assertEq(c.r3Bps, 1000);
    }

    /// D93/P32: no mint R3; at 50 % backing the NFT keeps per * backingBps, the creator the
    /// rest plus the rounding remainder. Every row sums to what arrived.
    function test_D93_creditMint_noMintR3() public whenBuilt {
        address w = redeemer.walletOf(creator);
        uint256 price = 3 * 1e6 + 2;
        stock.mint(w, price);
        vm.recordLogs();
        vm.prank(address(minter));
        redeemer.creditMint(drop, 3, _in(price), 0);
        for (uint256 id = 1; id <= 3; id++) {
            assertEq(redeemer.mintStockOf(drop, id), 500_000);
        }
        assertEq(redeemer.creatorStock(drop, address(stock)), 3 * 500_000 + 2, "remainder to the creator");
        assertEq(redeemer.booked(creator, address(stock)), price);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory l = logs[logs.length - 1];
        assertEq(l.topics[0], Redeemer.MintCredited.selector);
        (uint256 j, uint256 n, uint256 got, uint256 each, uint256 toCreator) =
            abi.decode(l.data, (uint256, uint256, uint256, uint256, uint256));
        assertEq(j, 0);
        assertEq(n, 3);
        assertEq(got, price);
        assertEq(each, 500_000);
        assertEq(toCreator, 3 * 500_000 + 2);
    }

    /// D94: a free drop's credit books nothing: no stock, no R-10 check, 0 backing.
    function test_D94_creditMint_free_zero() public whenBuilt {
        address fd = _fakeDrop();
        vm.prank(address(controller));
        redeemer.register(fd, creator, 0, 5000, 5000, 1000, _one(address(stock)));
        vm.prank(address(minter));
        redeemer.creditMint(fd, 2, new uint256[](0), 0);
        assertEq(redeemer.mintStockOf(fd, 1), 0);
        assertEq(redeemer.mintStockOf(fd, 2), 0);
        assertEq(redeemer.mintBackingOutstanding(fd, address(stock)), 0);
        assertEq(redeemer.creatorStock(fd, address(stock)), 0);
        assertEq(redeemer.collectionOf(fd).minted, 2);
    }

    /// D70: the price is USDC and says nothing about rounding; any positive price registers.
    function test_D70_register_anyPositiveUsdcPrice() public whenBuilt {
        address fd = _fakeDrop();
        vm.prank(address(controller));
        redeemer.register(fd, creator, 1, 5000, 0, 100, _one(address(stock)));
        assertEq(redeemer.collectionOf(fd).priceUsdc, 1);
    }

    /// R-10 moved to the credit (D70): the per-token stock bought must not be 0. P32: with
    /// no mint R3 there is no R3 slice to round away, so per > 0 is the whole check.
    function test_R10_creditMint_rejectsZeroPerTokenStock() public whenBuilt {
        address w = redeemer.walletOf(creator);
        stock.mint(w, 10_000);
        address bd = _fakeDrop();
        vm.prank(address(controller));
        redeemer.register(bd, creator, 1, 5000, 0, 1000, _one(address(stock)));
        vm.startPrank(address(minter));
        vm.expectRevert(Redeemer.BadPrice.selector);
        redeemer.creditMint(bd, 3, _in(2), 0); // per 0
        redeemer.creditMint(bd, 1, _in(39), 0); // was rejected under the 500 bps mint R3
        vm.stopPrank();
        assertEq(redeemer.mintStockOf(bd, 1), 19);
        // No backing: only per > 0 is required.
        address fd = _fakeDrop();
        vm.prank(address(controller));
        redeemer.register(fd, creator, 1, 0, 0, 100, _one(address(stock)));
        vm.startPrank(address(minter));
        redeemer.creditMint(fd, 1, _in(1), 0);
        vm.expectRevert(Redeemer.BadPrice.selector);
        redeemer.creditMint(fd, 2, _in(1), 0);
        vm.stopPrank();
    }

    function test_creditMint_onlyMinter() public whenBuilt {
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotMinter.selector, address(this)));
        redeemer.creditMint(drop, 1, _in(MINT_STOCK), 0);
    }

    /// A qty above uint64 must not wrap the minted counter (ledger vs supply). The
    /// balance check would also stop it today; the cast fails first, by itself.
    function test_creditMint_qtyAboveUint64_reverts() public whenBuilt {
        uint256 q = uint256(type(uint64).max) + 2;
        vm.prank(address(minter));
        vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflowedUintDowncast.selector, 64, q));
        redeemer.creditMint(drop, q, _in(q * 1e6), 0);
    }

    /// Pre-Mortem 3: a credit the wallet's balance does not cover reverts.
    function test_creditMint_unbacked_reverts() public whenBuilt {
        vm.prank(address(minter));
        vm.expectRevert(
            abi.encodeWithSelector(Redeemer.Unbacked.selector, creator, address(stock), 0, uint256(MINT_STOCK))
        );
        redeemer.creditMint(drop, 1, _in(MINT_STOCK), 0);
    }

    /// Shared mint split case table (plan Parity impact): the same JSON is asserted by
    /// the Yolko source repository (Faz 3). Expected values computed independently of the contract.
    function test_D70_mintSplit_sharedCaseTable() public whenBuilt {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/mint-split-cases.json"));
        uint256 n = vm.parseJsonUint(json, ".count");
        assertGt(n, 0);
        address w = redeemer.walletOf(creator);
        for (uint256 i; i < n; i++) {
            string memory k = string.concat(".cases[", vm.toString(i), "]");
            uint256 per = vm.parseJsonUint(json, string.concat(k, ".per"));
            uint16 b = uint16(vm.parseJsonUint(json, string.concat(k, ".backingBps")));
            address fd = _fakeDrop();
            vm.prank(address(controller));
            redeemer.register(fd, creator, 1, b, 0, 0, _one(address(stock))); // P32: no mint R3 in the table
            stock.mint(w, per);
            vm.prank(address(minter));
            redeemer.creditMint(fd, 1, _in(per), 0);
            assertEq(redeemer.mintStockOf(fd, 1), vm.parseJsonUint(json, string.concat(k, ".net")), "net");
            assertEq(
                redeemer.creatorStock(fd, address(stock)),
                vm.parseJsonUint(json, string.concat(k, ".creator")),
                "creator"
            );
        }
    }

    /// Redeem pays the token's own mint stock and clears it from the outstanding total.
    function test_D70_redeem_paysOwnMintStock_clearsOutstanding() public whenBuilt {
        _mint(drop, holder, 1);
        _setStockPrice(1e8, 100e6); // stock cheaper: more units per USDC
        _mint(drop, holder, 1);
        uint256 a = redeemer.mintStockOf(drop, 1);
        uint256 b = redeemer.mintStockOf(drop, 2);
        assertGt(b, a);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 2);
        assertEq(stock.balanceOf(holder), b);
        assertEq(redeemer.mintStockOf(drop, 2), 0);
        assertEq(_backing(drop, 2), 0);
        assertEq(redeemer.mintBackingOutstanding(drop, address(stock)), a);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), a + b, "each token pays its own mint stock");
        assertEq(redeemer.mintBackingOutstanding(drop, address(stock)), 0);
        assertEq(redeemer.mintStockOf(drop, 1), 0);
    }

    // @matrix B-40
    function test_receive_rejectsUnknownSender() public whenBuilt {
        vm.deal(address(this), 1 ether);
        uint256 before = address(redeemer).balance;
        (bool ok, bytes memory ret) = address(redeemer).call{value: 1}("");
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(Redeemer.UnexpectedEth.selector, address(this)));
        assertEq(address(redeemer).balance, before, "nothing kept");
    }

    function test_royaltyInfo_pointsToRedeemerPayee() public whenBuilt {
        _mint(drop, holder, 1);
        (address r, uint256 amt) = I721(drop).royaltyInfo(1, 1 ether);
        assertEq(r, redeemer.payeeOf(drop, 1));
        assertEq(amt, 0.05 ether);
    }

    // ------------------------------------------------------------ redeem (no swap)

    function test_redeem_safeTransfer_paysStockBacking() public whenBuilt {
        _mint(drop, holder, 1);
        vm.expectEmit(true, true, true, true, address(redeemer));
        emit Redeemer.RedeemedStock(drop, 1, holder, address(stock), MINT_BACKING, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), MINT_BACKING);
        assertTrue(redeemer.redeemed(drop, 1));
        assertEq(_backing(drop, 1), 0);
        assertEq(redeemer.booked(creator, address(stock)), MINT_GOT - MINT_BACKING);
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), MINT_GOT - MINT_BACKING);
    }

    function test_redeem_approved_ownerOnly() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).approve(address(redeemer), 1);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotOwner.selector, other));
        redeemer.redeem(drop, 1);
        vm.prank(holder);
        assertEq(redeemer.redeem(drop, 1), MINT_BACKING);
        assertEq(stock.balanceOf(holder), MINT_BACKING);
    }

    function test_redeem_burnedTokenCannotRedeemTwice() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        vm.prank(drop);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.AlreadyRedeemed.selector, drop, 1));
        redeemer.onERC721Received(holder, holder, 1, "");
    }

    function test_redeem_spoofedCollectionReverts() public whenBuilt {
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotRegistered.selector, address(this)));
        redeemer.onERC721Received(holder, holder, 1, "");
    }

    /// R-2: a blocked holder's stock becomes claimable, withdrawable to itself only,
    /// and only once the block lifts. Nobody else can pull it.
    function test_R2_blockedHolder_claimableStock_selfOnly() public whenBuilt {
        _mint(drop, holder, 1);
        stock.setBlocked(holder, true);
        vm.expectEmit(true, true, true, true, address(redeemer));
        emit Redeemer.RedeemedStock(drop, 1, holder, address(stock), MINT_BACKING, false);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(redeemer.claimableStock(drop, address(stock), holder), MINT_BACKING);
        assertEq(redeemer.booked(creator, address(stock)), MINT_GOT, "still booked in the wallet");
        vm.prank(other);
        assertEq(redeemer.withdrawStock(drop, address(stock)), 0, "another address has nothing");
        vm.prank(holder);
        vm.expectRevert(); // still blocked: the transfer reverts, the claim stays
        redeemer.withdrawStock(drop, address(stock));
        assertEq(redeemer.claimableStock(drop, address(stock), holder), MINT_BACKING);
        stock.setBlocked(holder, false);
        vm.prank(holder);
        assertEq(redeemer.withdrawStock(drop, address(stock)), MINT_BACKING);
        assertEq(stock.balanceOf(holder), MINT_BACKING);
        assertEq(redeemer.claimableStock(drop, address(stock), holder), 0);
    }

    /// A paused B20 defers every redeem the same way (never a revert, never lost).
    function test_R2_pausedStock_redeemDeferred() public whenBuilt {
        _mint(drop, holder, 1);
        stock.setPaused(true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(redeemer.claimableStock(drop, address(stock), holder), MINT_BACKING);
        stock.setPaused(false);
        vm.prank(holder);
        redeemer.withdrawStock(drop, address(stock));
        assertEq(stock.balanceOf(holder), MINT_BACKING);
    }

    /// R-1 / A10: a blocked custody wallet cannot send; redeem still burns and books
    /// the claim, nothing reverts, other creators are unaffected.
    function test_R1_blockedCustody_isolatedToOneCreator() public whenBuilt {
        address c2 = makeAddr("creator-2");
        address d2 = _newDrop(c2);
        _mint(drop, holder, 1);
        _mint(d2, holder, 1);
        stock.setBlocked(redeemer.walletOf(creator), true);
        vm.startPrank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        I721(d2).safeTransferFrom(holder, address(redeemer), 1);
        vm.stopPrank();
        assertEq(redeemer.claimableStock(drop, address(stock), holder), MINT_BACKING, "creator 1 blocked: deferred");
        assertEq(stock.balanceOf(holder), MINT_BACKING, "creator 2 paid");
    }

    // ------------------------------------------------------------ royalty: harvest

    function test_harvest_splitsEthRoyalty_backingPendingOnPayee() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        address p = redeemer.payeeOf(drop, 1);
        assertEq(p.code.length, 0, "undeployed payee holds ETH (A12)");
        redeemer.harvest(drop, 1);
        uint256 g = 1 ether * uint256(ROYALTY_BACKING_BPS) / 10_000;
        uint256 back = g - g * R3_BPS / 10_000;
        uint256 fee = 1 ether * uint256(R3_BPS) / 10_000;
        assertEq(redeemer.pendingEth(drop, 1), back);
        assertEq(p.balance, back, "backing stays on the payee");
        assertEq(redeemer.feeOwed(), fee);
        assertEq(redeemer.accrued(drop), 1 ether - back - fee);
        assertEq(redeemer.walletOf(creator).balance, 1 ether - back - fee);
        // Second harvest with nothing new is a no-op.
        redeemer.harvest(drop, 1);
        assertEq(redeemer.pendingEth(drop, 1), back);
    }

    /// AUD-01 / D36: ETH, WETH and USDC go through the one split (shared case table).
    function test_AUD01_splitCaseTable_ethWethUsdc() public whenBuilt {
        RoyaltySplitCases.Case[] memory cs = RoyaltySplitCases.all();
        uint256 hit;
        for (uint256 i; i < cs.length; i++) {
            RoyaltySplitCases.Case memory k = cs[i];
            if (k.royaltyBackingBps != ROYALTY_BACKING_BPS || k.r3Bps != R3_BPS) continue;
            hit++;
            for (uint256 asset; asset < 3; asset++) {
                uint256 id = _mint(drop, holder, 1);
                if (!k.live) {
                    vm.prank(holder);
                    I721(drop).safeTransferFrom(holder, address(redeemer), id);
                }
                _royaltyIn(id, asset, k.fresh);
                uint256 accEth = redeemer.accrued(drop);
                uint256 accUsdc = redeemer.accruedUsdc(drop);
                uint256 feeE = redeemer.feeOwed();
                uint256 feeU = redeemer.feeOwedUsdc();
                redeemer.harvest(drop, id);
                if (asset == 2) {
                    assertEq(redeemer.pendingUsdc(drop, id), k.backing, "usdc backing");
                    assertEq(redeemer.accruedUsdc(drop) - accUsdc, k.creator, "usdc creator");
                    assertEq(redeemer.feeOwedUsdc() - feeU, k.fee, "usdc fee");
                } else {
                    assertEq(redeemer.pendingEth(drop, id), k.backing, "eth backing");
                    assertEq(redeemer.accrued(drop) - accEth, k.creator, "eth creator");
                    assertEq(redeemer.feeOwed() - feeE, k.fee, "eth fee");
                }
            }
        }
        assertEq(hit, 4, "D78: the 10% royalty R3 cases ran");
    }

    function test_postBurnRoyalty_goesToCreator_lessR3() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1);
        assertEq(redeemer.pendingEth(drop, 1), 0);
        assertEq(redeemer.accrued(drop), (1 ether - _rFee(1 ether)));
        assertEq(redeemer.feeOwed(), _rFee(1 ether));
    }

    // ------------------------------------------------------------ royalty: conversion

    function test_harvestAndConvert_ethAndUsdcBackingBecomeStock() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        usdcT.mint(redeemer.payeeOf(drop, 1), 300e6);
        uint256 out = redeemer.harvestAndConvert(drop, 1, _route());
        uint256 ethBack = _rBack(1 ether); // 1 ETH * 50% - its R3 slice
        uint256 usdcBack = _rBack(300e6);
        // ETH -> USDC at 3000, then USDC -> stock at 150 (8 decimals).
        uint256 usdc = ethBack * 3000e6 / 1e18 + usdcBack;
        uint256 want = usdc * 1e8 / 150e6;
        assertEq(out, want);
        assertEq(redeemer.royaltyStock(drop, 1), want);
        assertEq(redeemer.pendingEth(drop, 1), 0);
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
        assertEq(_backing(drop, 1), MINT_BACKING + want);
        assertEq(redeemer.booked(creator, address(stock)), MINT_GOT + want);
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), MINT_GOT + want, "stock lands in custody");
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), MINT_BACKING + want, "redeem pays both, no swap");
    }

    function test_convert_failures_leaveBackingPending() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1);
        uint256 pend = redeemer.pendingEth(drop, 1);
        MockCLPool fake = new MockCLPool(address(wethT), address(usdcT), 50, 3000e6, 1e18);

        _expectConvertFail(Redeemer.Route(address(fake), address(stockPool), 0), abi.encodeWithSelector(StockConverter.PoolNotCanonical.selector, address(fake)));
        _expectConvertFail(Redeemer.Route(address(ethPool), address(ethPool), 0), abi.encodeWithSelector(StockConverter.PoolNotCanonical.selector, address(ethPool)));
        // Pool price 2% under the ETH feed: beyond ethMaxSlippageBps (100).
        ethPool.setPrice(2940e6, 1e18);
        _expectConvertFail(_route(), abi.encodeWithSelector(StockConverter.BelowMinOut.selector, pend * 2940e6 / 1e18, pend * 3000e6 / 1e18 * 9900 / 10_000));
        ethPool.setPrice(3000e6, 1e18);
        // Stale stock feed (D16).
        stockFeed.set(STOCK_PRICE, 1, block.timestamp - 26 hours - 1);
        _expectConvertFail(_route(), abi.encodeWithSelector(StockConverter.StaleFeed.selector, address(stockFeed), block.timestamp - 26 hours - 1));
        stockFeed.set(STOCK_PRICE, 1, block.timestamp);
        // The caller's own floor.
        _expectConvertFail(Redeemer.Route(address(ethPool), address(stockPool), type(uint256).max), bytes(""));
        assertEq(redeemer.pendingEth(drop, 1), pend, "still pending after every failure");
        assertEq(redeemer.payeeOf(drop, 1).balance, pend);
        assertGt(redeemer.harvestAndConvert(drop, 1, _route()), 0, "a good route converts later");
    }

    /// K-08 (S61, StockConverter line 152 mutant): a caller floor above the feed floor
    /// binds: one unit over the swap's output fails with BelowMinOut(out, floor), the
    /// exact output converts.
    function test_convert_callerFloorAboveFeedFloor_binds() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        uint256 want = _rBack(1 ether) * 3000e6 / 1e18 * 1e8 / 150e6;
        uint256 feedFloor = StockConverter(redeemer.converter()).stockFloor(address(stock), want * 150e6 / 1e8);
        assertLt(feedFloor, want, "caller floor is the binding one");
        _expectConvertFail(
            Redeemer.Route(address(ethPool), address(stockPool), want + 1),
            abi.encodeWithSelector(StockConverter.BelowMinOut.selector, want, want + 1)
        );
        assertEq(redeemer.harvestAndConvert(drop, 1, Redeemer.Route(address(ethPool), address(stockPool), want)), want);
        assertEq(redeemer.royaltyStock(drop, 1), want);
    }

    /// AUD-04: a down sequencer (or within grace) leaves the backing pending.
    function test_AUD04_sequencerDown_convertDeferred() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        sequencer.set(1, block.timestamp - 1 days, block.timestamp);
        _expectConvertFail(_route(), abi.encodeWithSelector(StockConverter.SequencerDown.selector));
        uint256 t = block.timestamp - 3599;
        sequencer.set(0, t, block.timestamp);
        _expectConvertFail(_route(), abi.encodeWithSelector(StockConverter.SequencerGrace.selector, t));
        sequencer.set(0, block.timestamp - 3600, block.timestamp);
        assertGt(redeemer.harvestAndConvert(drop, 1, _route()), 0);
    }

    function _stripSelector(bytes memory r) internal pure returns (bytes memory a) {
        a = new bytes(r.length - 4);
        for (uint256 i; i < a.length; i++) a[i] = r[i + 4];
    }

    /// F36: below the fixed leg gas the call reverts (a starved call never passes for a failed route).
    // @matrix B-44 E-29
    function test_F36_convert_lowGas_reverts_enoughGas_converts() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        Redeemer.Route memory r = _route();
        uint256 pending = redeemer.pendingEth(drop, 1);
        (bool ok, bytes memory ret) =
            address(redeemer).call{gas: 1_000_000}(abi.encodeCall(Redeemer.harvestAndConvert, (drop, 1, r)));
        assertFalse(ok, "starved");
        assertEq(bytes4(ret), Redeemer.InsufficientGasForConvert.selector);
        (, uint256 need) = abi.decode(_stripSelector(ret), (uint256, uint256));
        assertEq(need, redeemer.CONVERT_GAS() * 64 / 63 + 100_000, "need = CONVERT_GAS * 64/63 + CONVERT_RESERVE");
        assertEq(redeemer.royaltyStock(drop, 1), 0);
        assertEq(redeemer.pendingEth(drop, 1), pending, "pending untouched");
        assertGt(redeemer.harvestAndConvert{gas: 3_000_000}(drop, 1, r), 0);
        assertEq(redeemer.CONVERT_GAS(), 1_600_000);
    }

    function test_convertLeg_onlySelf() public whenBuilt {
        vm.expectRevert(Redeemer.NotSelf.selector);
        redeemer.convertLeg(drop, 1, _route());
    }

    function test_convert_redeemedToken_noop() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        _payRoyalty(drop, 1, 1 ether);
        assertEq(redeemer.harvestAndConvert(drop, 1, _route()), 0);
        assertEq(redeemer.accrued(drop), (1 ether - _rFee(1 ether)), "post-burn royalty: creator");
    }

    /// Redeem with pending (unconverted) backing pays it as ETH/USDC, as is.
    function test_redeem_paysPendingEthAndUsdcAsIs() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        usdcT.mint(redeemer.payeeOf(drop, 1), 300e6);
        uint256 eth0 = holder.balance;
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), MINT_BACKING);
        assertEq(holder.balance - eth0, _rBack(1 ether));
        assertEq(usdcT.balanceOf(holder), _rBack(300e6));
    }

    /// FR-1: USDC backing that cannot leave a blacklisted payee at redeem is owed to the
    /// holder and released once the payee is cleared (it used to stay on the payee forever).
    function test_FR1_stuckUsdc_redeem_releasedToHolderAfterUnblacklist() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        redeemer.harvest(drop, 1);
        assertEq(redeemer.pendingUsdc(drop, 1), _rBack(300e6));
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(usdcT.balanceOf(holder), 0, "nothing could leave the payee");
        assertEq(redeemer.stuckUsdcTo(drop, 1), holder);

        vm.expectRevert(abi.encodeWithSelector(Redeemer.StillStuck.selector, drop, 1));
        redeemer.releaseStuckUsdc(drop, 1);

        usdcT.blacklist(p, false);
        vm.prank(makeAddr("anyone"));
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(holder), _rBack(300e6), "to the recorded holder only");
        assertEq(usdcT.balanceOf(p), 0);
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
        assertEq(redeemer.stuckUsdcTo(drop, 1), address(0));
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotStuck.selector, drop, 1));
        redeemer.releaseStuckUsdc(drop, 1);
    }

    /// FR-1, holder blacklisted too: the release defers to claimableUsdc[holder].
    function test_FR1_stuckUsdc_holderBlacklisted_defersToClaimable() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        redeemer.harvest(drop, 1);
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        usdcT.blacklist(p, false);
        usdcT.blacklist(holder, true);
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(redeemer.claimableUsdc(holder), _rBack(300e6));
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
    }

    /// FR-1, holder == 0 branch (D27 stranded; F31 burn is gone, D91): the stuck USDC is owed to the creator.
    function test_FR1_stuckUsdc_stranded_releasedToCreator() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        redeemer.harvest(drop, 1);
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).transferFrom(holder, address(redeemer), 1); // D27 stranded: holder == 0 branch
        redeemer.burnStranded(drop, 1);
        assertEq(redeemer.stuckUsdcTo(drop, 1), creator);
        usdcT.blacklist(p, false);
        uint256 c0 = usdcT.balanceOf(creator);
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(creator) - c0, _rBack(300e6));
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
    }

    function test_FR1_releaseStuckUsdc_cleanToken_reverts() public whenBuilt {
        _mint(drop, holder, 1);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotStuck.selector, drop, 1));
        redeemer.releaseStuckUsdc(drop, 1);
    }

    function test_redeem_holderRejectsEth_pendingEthDeferred() public whenBuilt {
        EthRejecter h = new EthRejecter();
        _mint(drop, address(h), 1);
        _payRoyalty(drop, 1, 1 ether);
        h.send(drop, address(redeemer), 1);
        assertEq(redeemer.claimable(address(h)), _rBack(1 ether));
        assertEq(stock.balanceOf(address(h)), MINT_BACKING, "stock still pushed");
    }

    // ------------------------------------------------------------ D27 / F31 / R-8

    function test_D27_burnStranded_backingToCreator() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvestAndConvert(drop, 1, _route());
        uint256 rs = redeemer.royaltyStock(drop, 1);
        vm.prank(holder);
        I721(drop).transferFrom(holder, address(redeemer), 1);
        uint256 cs = redeemer.creatorStock(drop, address(stock));
        redeemer.burnStranded(drop, 1);
        assertEq(redeemer.creatorStock(drop, address(stock)) - cs, MINT_BACKING + rs);
        assertEq(redeemer.booked(creator, address(stock)), MINT_GOT + rs, "moved, still booked");
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotStranded.selector, drop, 1));
        redeemer.burnStranded(drop, 1);
    }

    function test_D27_burnStranded_requiresRedeemerOwnsToken() public whenBuilt {
        _mint(drop, holder, 1);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotStranded.selector, drop, 1));
        redeemer.burnStranded(drop, 1);
    }

    /// F31/R-8 (D91): the holder cannot burn, so the backing can no longer drift to the
    /// creator by a holder mistake. The token stays alive and keeps its full backing.
    function test_F31_holderBurnReverts_backingStays() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        uint256 cs = redeemer.creatorStock(drop, address(stock));
        vm.prank(holder);
        vm.expectRevert(YolkoDrop.NotRedeemer.selector);
        I721(drop).burn(1);
        assertEq(I721(drop).ownerOf(1), holder);
        assertFalse(redeemer.redeemed(drop, 1));
        assertEq(redeemer.mintStockOf(drop, 1), MINT_BACKING);
        assertEq(redeemer.creatorStock(drop, address(stock)), cs);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), MINT_BACKING, "redeem still pays the holder");
    }

    // ------------------------------------------------------------ creator claim (D37, AUD-02/03)

    function test_D37_claim_paysSelectedDrops_ethUsdcStock_toCreator() public whenBuilt {
        address d2 = _newDrop(creator);
        _mint(drop, holder, 2);
        _mint(d2, holder, 3);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1);
        uint256 eth0 = creator.balance;
        vm.prank(other); // anyone triggers
        uint256 paid = redeemer.claim(creator, _one(drop));
        assertEq(paid, 1 ether - _rBack(1 ether) - _rFee(1 ether));
        assertEq(creator.balance - eth0, paid);
        assertEq(stock.balanceOf(creator), 2 * MINT_CREATOR, "drop 1's stock share only");
        assertEq(redeemer.creatorStock(d2, address(stock)), 3 * MINT_CREATOR, "drop 2 untouched");
        assertEq(_backing(drop, 1), MINT_BACKING, "backing never touched");
    }

    function test_AUD02_claimRejectsOtherCreatorsDrop() public whenBuilt {
        address dOther = _newDrop(makeAddr("other-creator"));
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotCreatorsDrop.selector, dOther));
        redeemer.claim(creator, _one(dOther));
    }

    function test_AUD02_claimGasIndependentOfDropCount() public whenBuilt {
        _mint(drop, holder, 1);
        redeemer.claim(creator, _one(drop));
        _mint(drop, holder, 1);
        uint256 g = gasleft();
        redeemer.claim(creator, _one(drop));
        uint256 small = g - gasleft();
        for (uint256 i; i < 30; i++) {
            _mint(_newDrop(creator), holder, 1);
        }
        _mint(drop, holder, 1);
        g = gasleft();
        redeemer.claim(creator, _one(drop));
        uint256 large = g - gasleft();
        assertApproxEqAbs(large, small, 5_000, "no per-drop walk");
    }

    function test_claim_blockedCreator_stockDeferred_ethStillPaid() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1);
        stock.setBlocked(creator, true);
        vm.expectEmit(true, true, false, true, address(redeemer));
        emit Redeemer.StockClaimDeferred(drop, address(stock), MINT_CREATOR);
        uint256 paid = redeemer.claim(creator, _one(drop));
        assertGt(paid, 0, "ETH paid");
        assertEq(redeemer.creatorStock(drop, address(stock)), MINT_CREATOR, "stock stays booked");
        stock.setBlocked(creator, false);
        redeemer.claim(creator, _one(drop));
        assertEq(stock.balanceOf(creator), MINT_CREATOR);
    }

    function test_AUD03_rejectingCreatorDeferredToClaimable() public whenBuilt {
        address c = address(new EthRejecter());
        address dr = _newDrop(c);
        _mint(dr, holder, 1);
        _payRoyalty(dr, 1, 1 ether);
        redeemer.harvest(dr, 1);
        uint256 share = redeemer.accrued(dr);
        vm.expectEmit(true, false, false, true, address(redeemer));
        emit Redeemer.CreatorClaimDeferred(c, share);
        redeemer.claim(c, _one(dr));
        assertEq(redeemer.claimable(c), share);
        address sink = makeAddr("creator-sink");
        vm.prank(c);
        redeemer.withdrawClaimable(payable(sink));
        assertEq(sink.balance, share);
    }

    function test_AUD02_sweepUnattributedPaysDonationOnly() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1);
        address w = redeemer.walletOf(creator);
        vm.deal(address(this), 1 ether);
        (bool ok,) = w.call{value: 1 ether}("");
        assertTrue(ok);
        uint256 before = creator.balance;
        assertEq(redeemer.sweepUnattributed(creator), 1 ether);
        assertEq(creator.balance - before, 1 ether);
        assertEq(w.balance, redeemer.accruedTotal(creator), "booked share stays");
    }

    // ------------------------------------------------------------ R3

    /// P32: R3 is royalty only (ETH and USDC); the mint's stock never leaves custody as a fee.
    function test_flushFee_ethAndUsdc() public whenBuilt {
        _mint(drop, holder, 2);
        _payRoyalty(drop, 1, 1 ether);
        usdcT.mint(redeemer.payeeOf(drop, 1), 100e6);
        redeemer.harvest(drop, 1);
        redeemer.flushFee();
        assertEq(feeSink.balance, _rFee(1 ether));
        assertEq(usdcT.balanceOf(feeSink), _rFee(100e6));
        assertEq(stock.balanceOf(feeSink), 0, "P32: no mint R3");
        assertEq(redeemer.booked(creator, address(stock)), 2 * MINT_GOT);
    }

    function test_AUD01_flushFeeUsdcFailureKeepsOwed() public whenBuilt {
        _mint(drop, holder, 1);
        usdcT.mint(redeemer.payeeOf(drop, 1), 100e6);
        redeemer.harvest(drop, 1);
        usdcT.blacklist(feeSink, true);
        redeemer.flushFee();
        assertEq(redeemer.feeOwedUsdc(), _rFee(100e6));
    }

    // ------------------------------------------------------------ D35 split (R-10)

    /// P32: the two slices always sum to the price, remainders land on the creator.
    function testFuzz_D35_mintSplit_sumsToPrice(uint128 price, uint16 backingBps) public pure {
        price = uint128(bound(price, 1, type(uint96).max));
        backingBps = uint16(bound(backingBps, 0, 10_000));
        uint256 net = uint256(price) * backingBps / 10_000;
        uint256 toCreator = uint256(price) - net; // must not underflow
        assertEq(net + toCreator, price);
    }

    function test_D35_creditMint_matchesSplit() public whenBuilt {
        _mint(drop, holder, 3);
        assertEq(
            redeemer.mintBackingOutstanding(drop, address(stock)) + redeemer.creatorStock(drop, address(stock)),
            3 * MINT_STOCK
        );
    }

    /// Fuzz over the credit: any (qty, stockIn) that passes R-10 sums to stockIn.
    function testFuzz_D70_creditMint_sumsToStockIn(uint8 q, uint64 stockIn) public whenBuilt {
        uint256 qty = bound(q, 1, 20);
        uint256 amt = bound(stockIn, 200 * qty, 1e14);
        address w = redeemer.walletOf(creator);
        stock.mint(w, amt);
        vm.prank(address(minter));
        redeemer.creditMint(drop, qty, _in(amt), 0);
        uint256 rows = redeemer.mintBackingOutstanding(drop, address(stock)) + redeemer.creatorStock(drop, address(stock));
        assertEq(rows, amt);
        uint256 s;
        for (uint256 i = 1; i <= qty; i++) {
            s += redeemer.mintStockOf(drop, i);
        }
        assertEq(s, redeemer.mintBackingOutstanding(drop, address(stock)));
        assertEq(redeemer.booked(creator, address(stock)), amt);
    }

    // ------------------------------------------------------------ D33 proxies

    function test_D33_walletIsMinimalProxy_redeemerOnly() public whenBuilt {
        _mint(drop, holder, 1);
        address w = redeemer.walletOf(creator);
        assertEq(w.code.length, 51);
        vm.expectRevert(abi.encodeWithSelector(RedeemerWallet.NotRedeemer.selector, address(this)));
        RedeemerWallet(payable(w)).transferToken(address(stock), address(this), 1);
        vm.expectRevert(abi.encodeWithSelector(RedeemerWallet.NotRedeemer.selector, address(this)));
        RedeemerWallet(payable(w)).release(0);
        vm.expectRevert(abi.encodeWithSelector(RedeemerWallet.NotRedeemer.selector, address(this)));
        RedeemerWallet(payable(w)).unwrap(address(wethT));
    }

    /// S8: a 2,300-gas stipend send lands on a deployed proxy payee.
    function test_D33_S8_stipendSendLandsOnDeployedProxy() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1); // deploys the payee
        address p = redeemer.payeeOf(drop, 1);
        assertEq(p.code.length, 51);
        vm.deal(address(this), 1 ether);
        payable(p).transfer(0.1 ether);
        assertEq(p.balance, _rBack(1 ether) + 0.1 ether);
    }

    // ------------------------------------------------------------ helpers

    /// A single-stock drop's `creditMint` stockIn.
    function _in(uint256 a) internal pure returns (uint256[] memory xs) {
        xs = new uint256[](1);
        xs[0] = a;
    }

    function _royaltyIn(uint256 id, uint256 asset, uint256 amount) internal {
        address p = redeemer.payeeOf(drop, id);
        if (asset == 0) {
            _payRoyalty(drop, id, amount);
        } else if (asset == 1) {
            vm.deal(address(this), amount);
            wethT.deposit{value: amount}();
            wethT.transfer(p, amount);
        } else {
            usdcT.mint(p, amount);
        }
    }

    function _expectConvertFail(Redeemer.Route memory r, bytes memory reason) internal {
        vm.recordLogs();
        assertEq(redeemer.harvestAndConvert(drop, 1, r), 0, "no stock out");
        bool seen;
        bytes32 topic = Redeemer.ConvertFailed.selector;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == topic) {
                seen = true;
                if (reason.length != 0) assertEq(abi.decode(logs[i].data, (bytes)), reason, "reason");
            }
        }
        assertTrue(seen, "ConvertFailed emitted");
    }
}

/// A codeless-drop stand-in for register(), wired like a real drop: today's
/// `config().fundsRecipient` and the D91 wires (redeemer, minter, payee init hash).
contract FakeDrop {
    address immutable fr;
    address public immutable redeemer;
    address public immutable minter;
    bytes32 public immutable payeeInitCodeHash;

    constructor(address fundsRecipient, address redeemer_, address minter_, bytes32 payeeInitCodeHash_) {
        fr = fundsRecipient;
        redeemer = redeemer_;
        minter = minter_;
        payeeInitCodeHash = payeeInitCodeHash_;
    }

    function config() external view returns (address, uint64, uint16, address) {
        return (address(0), 0, 0, fr);
    }
}
