// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {ImplFactory} from "./StockConverterUnit.t.sol";

/// K-08 (S61, F7b.5): tests for YolkoMinter and Redeemer mutants that survived the
/// mutation run. Each test names the line it pins.
contract MutationGapsK08Test is Backed721Setup {
    address alice = makeAddr("alice");

    function setUp() public {
        _setUpStack();
    }

    // ------------------------------------------------------------------ YolkoMinter

    /// YolkoMinter L257-258: the constructor reads each factory's pool implementation
    /// (P29), which `CLPools.check` later compares a leg pool against.
    function test_minter_constructorReadsPoolImplementations() public {
        address i1 = makeAddr("impl1");
        address i2 = makeAddr("impl2");
        YolkoMinter m = new YolkoMinter(
            address(controller), address(redeemer), pr, treasury, address(usdcT), address(wethT),
            address(new ImplFactory(i1)), address(new ImplFactory(i2))
        );
        assertEq(m.poolImpl1(), i1);
        assertEq(m.poolImpl2(), i2);
    }

    /// YolkoMinter L270: configure emits SaleConfigured with the stored sale (the indexer's
    /// only source for a drop's price and window).
    function test_minter_configureEmitsSaleConfigured() public {
        vm.recordLogs();
        address dr = _newDrop(creator);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        YolkoMinter.Sale memory s = minter.saleOf(dr);
        bool found;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(minter) || logs[i].topics[0] != YolkoMinter.SaleConfigured.selector) continue;
            assertFalse(found, "one event");
            found = true;
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(dr))));
            assertEq(logs[i].data, abi.encode(s.priceUsdc, s.start, s.end, s.maxPerAddress, s.feeWaived));
        }
        assertTrue(found, "SaleConfigured");
        assertEq(s.priceUsdc, PRICE_USDC);
    }

    // ------------------------------------------------------------------ Redeemer

    /// Redeemer L434 (the guard before L435; not a survivor, pinned with it): royalty reaching a redeemed token's payee is harvested to the creator
    /// and harvestAndConvert returns 0 instead of reverting (the keeper's batch goes on).
    function test_harvestAndConvert_redeemedTokenReturnsZero() public {
        _mint(drop, alice, 1);
        vm.startPrank(alice);
        I721(drop).approve(address(redeemer), 1);
        redeemer.redeem(drop, 1);
        vm.stopPrank();
        _payRoyalty(drop, 1, 1 ether);
        uint256 acc0 = redeemer.accrued(drop);
        assertEq(redeemer.harvestAndConvert(drop, 1, _route()), 0);
        assertGt(redeemer.accrued(drop), acc0, "royalty to creator");
        assertEq(redeemer.pendingEth(drop, 1), 0);
        assertEq(redeemer.royaltyStock(drop, 1), 0);
    }

    /// Redeemer L435: a live token with nothing pending returns 0 without a swap (the
    /// keeper calls every token; one with no royalty must not revert its batch).
    function test_harvestAndConvert_nothingPendingReturnsZero() public {
        _mint(drop, alice, 1);
        uint256 got0 = stock.balanceOf(address(stockPool));
        assertEq(redeemer.harvestAndConvert(drop, 1, _route()), 0);
        assertEq(stock.balanceOf(address(stockPool)), got0, "no swap");
        assertEq(redeemer.royaltyStock(drop, 1), 0);
        assertEq(redeemer.pendingEth(drop, 1), 0);
    }

    /// Redeemer L487 + L506: a creator's USDC (a mint that fell back to USDC) is paid by
    /// claim, zeroed on the drop, and announced with UsdcClaimed.
    function test_claim_paysAccruedUsdc() public {
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, REWARD);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs1(address(stockPool), MINT_GOT + 1));
        vm.stopPrank();
        uint256 u = redeemer.accruedUsdc(drop);
        assertGt(u, 0, "fell back to USDC");
        uint256 bal0 = usdcT.balanceOf(creator);
        vm.expectEmit(true, false, false, true, address(redeemer));
        emit Redeemer.UsdcClaimed(creator, u, true);
        _claimAll(creator);
        assertEq(redeemer.accruedUsdc(drop), 0);
        assertEq(usdcT.balanceOf(creator) - bal0, u);
        // A second claim pays nothing more.
        _claimAll(creator);
        assertEq(usdcT.balanceOf(creator) - bal0, u);
    }
}
