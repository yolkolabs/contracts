// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {RedeemerWallet} from "../../src/RedeemerWallet.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DropController} from "../../src/DropController.sol";

/// Test sprint F1.3 (S48 A/E rows): state transitions no test walked end to end.
contract TransitionsTest is Backed721Setup {
    address holder = makeAddr("holder");
    address other = makeAddr("other");

    function setUp() public {
        _setUpStack();
    }

    // @matrix A-24 A-60 B-61 E-07
    /// The registry brake (feed = 0, D75/CR-13) on an existing drop, start to finish:
    /// a mint falls back to USDC and completes, the royalty convert fails soft with the
    /// converter's StockNotAllowed, redeem still pays, and lifting the brake converts again.
    function test_brake_mintFallsBack_convertSoft_redeemPays_liftConverts() public {
        _mint(drop, holder, 1); // id 1, credited before the brake
        _payRoyalty(drop, 1, 1 ether);
        _setFeed(address(0)); // the brake

        uint256 accrued0 = redeemer.accruedUsdc(drop);
        uint256 id2 = _mint(drop, other, 1);
        assertEq(I721(drop).ownerOf(id2), other, "the mint completes");
        _assertMintDeferred(drop, id2, 1, accrued0);
        StockConverter cv = StockConverter(redeemer.converter());
        vm.expectRevert(abi.encodeWithSelector(StockConverter.StockNotAllowed.selector, address(stock)));
        cv.stockFloor(address(stock), 1e6);

        uint256 pend = _expectConvertFail(1, abi.encodeWithSelector(StockConverter.StockNotAllowed.selector, address(stock)));
        assertEq(redeemer.royaltyStock(drop, 1), 0);

        // redeem under the brake: the mint stock and the pending ETH, no swap
        uint256 eth0 = other.balance;
        vm.prank(other);
        I721(drop).safeTransferFrom(other, address(redeemer), id2);
        assertEq(usdcT.balanceOf(other), redeemer.collectionOf(drop).backingBps * uint256(PRICE_USDC) / 10_000, "fallen-back USDC backing paid");
        assertEq(other.balance, eth0);

        _setFeed(address(stockFeed)); // lifted (allowed stays false: delisted, the drop keeps converting)
        uint256 out = redeemer.harvestAndConvert(drop, 1, _route());
        assertEq(out, pend * 3000e6 / 1e18 * 1e8 / 150e6);
        assertEq(redeemer.royaltyStock(drop, 1), out);
        assertEq(redeemer.pendingEth(drop, 1), 0);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), MINT_BACKING + out);
    }

    // @matrix A-53
    /// Payee wallets are RedeemerWallet proxies too: only the Redeemer moves their funds,
    /// one per (drop, token), distinct from the creator's custody wallet.
    function test_payeeWallet_redeemerOnly_perToken() public {
        _mint(drop, holder, 2);
        address p1 = redeemer.payeeOf(drop, 1);
        address p2 = redeemer.payeeOf(drop, 2);
        address w = redeemer.walletOf(creator);
        assertTrue(p1 != p2 && p1 != w && p2 != w);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvest(drop, 1); // deploys p1
        assertEq(p1.code.length, 51, "minimal proxy");
        usdcT.mint(p1, 1e6);
        vm.expectRevert(abi.encodeWithSelector(RedeemerWallet.NotRedeemer.selector, address(this)));
        RedeemerWallet(payable(p1)).transferToken(address(usdcT), address(this), 1e6);
        vm.expectRevert(abi.encodeWithSelector(RedeemerWallet.NotRedeemer.selector, address(this)));
        RedeemerWallet(payable(p1)).release(1);
        vm.expectRevert(abi.encodeWithSelector(RedeemerWallet.NotRedeemer.selector, address(this)));
        RedeemerWallet(payable(p1)).unwrap(address(wethT));
        assertEq(usdcT.balanceOf(p1), 1e6);
        // another creator gets another custody wallet
        address c2 = makeAddr("creator-2");
        address d2 = _newDrop(c2);
        _mint(d2, holder, 1);
        assertTrue(redeemer.walletOf(c2) != w);
        assertEq(stock.balanceOf(redeemer.walletOf(c2)), MINT_GOT);
    }

    // @matrix A-06
    /// The per-recipient counter is written only when a limit or a gate exists.
    function test_mintedTo_onlyCountedWithLimitOrGate() public {
        // _params(): maxPerAddress 0, no gate
        _mint(drop, holder, 3);
        assertEq(minter.mintedTo(drop, holder), 0, "unlimited, ungated: no counter");
        DropController.DropParams memory p = _params();
        p.maxPerAddress = 4;
        vm.prank(creator);
        address limited = controller.createDrop(p);
        _mint(limited, holder, 3);
        assertEq(minter.mintedTo(limited, holder), 3);
    }

    // ------------------------------------------------------------ helpers

    function _setFeed(address feed) internal {
        registry.setStock(address(stock), YolkoRegistry.StockConfig(false, 1, 100, type(uint128).max, feed));
    }

    /// Returns the token's pendingEth, unchanged by the failed convert.
    function _expectConvertFail(uint256 id, bytes memory reason) internal returns (uint256 pend) {
        redeemer.harvest(drop, id);
        pend = redeemer.pendingEth(drop, id);
        vm.recordLogs();
        assertEq(redeemer.harvestAndConvert(drop, id, _route()), 0, "no stock out");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == Redeemer.ConvertFailed.selector) {
                seen = true;
                assertEq(abi.decode(logs[i].data, (bytes)), reason, "reason");
            }
        }
        assertTrue(seen, "ConvertFailed emitted");
        assertEq(redeemer.pendingEth(drop, id), pend);
    }
}
