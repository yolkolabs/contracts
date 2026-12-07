// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {DropController} from "../../src/DropController.sol";
import {MockB20} from "../utils/MockB20.sol";

/// D98: authorised airdrop of stock into NFT backing (`topUp` / `topUpRange`).
/// Plan: (internal doc) (K1–K11).
contract RedeemerTopUpTest is Backed721Setup {
    address holder = makeAddr("holder");
    address other = makeAddr("other");
    uint256 constant AMT = 1e8; // 1 stock unit (8 dec)

    function setUp() public {
        _setUpStack();
    }

    /// The admin (feeSink by default, K1) holds `amount` stock and has approved the Redeemer.
    function _fundAdmin(uint256 amount) internal {
        address a = redeemer.airdropAdmin();
        stock.mint(a, amount);
        vm.prank(a);
        stock.approve(address(redeemer), amount);
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory x) {
        x = new uint256[](2);
        x[0] = a;
        x[1] = b;
    }

    function _one(uint256 a) internal pure returns (uint256[] memory x) {
        x = new uint256[](1);
        x[0] = a;
    }

    function _assertLedger() internal view {
        address w = redeemer.walletOf(creator);
        assertEq(stock.balanceOf(w), redeemer.booked(creator, address(stock)), "custody == booked");
        address[] memory hs = new address[](1);
        hs[0] = holder;
        assertEq(_dropStockRows(drop, 5, hs), redeemer.booked(creator, address(stock)), "booked == rows");
    }

    // ------------------------------------------------------------ role (K1, K11)

    function test_D98_airdropAdmin_defaultsToFeeSink() public whenBuilt {
        assertEq(redeemer.airdropAdmin(), feeSink);
    }

    /// The constructor's default admin is announced like every later change (0 -> feeSink), so an
    /// indexer that follows AirdropAdminSet knows the admin from block one. K-08: the CR mutant that
    /// comments this emit out survived every test (F8, 2026-12-05).
    function test_D98_constructor_emitsAirdropAdminSet() public whenBuilt {
        Redeemer.SwapConfig memory sc = Redeemer.SwapConfig(
            address(registry), address(wethT), address(usdcT), address(ethFeed), address(cl1), address(cl2), address(sequencer), 100
        );
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectEmit(true, true, false, false, next);
        emit Redeemer.AirdropAdminSet(address(0), feeSink);
        Redeemer r = new Redeemer(address(controller), address(minter), feeSink, sc);
        assertEq(address(r), next);
        assertEq(r.airdropAdmin(), feeSink);
    }

    function test_D98_setAirdropAdmin_onlyFeeSink() public whenBuilt {
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotFeeSink.selector, other));
        redeemer.setAirdropAdmin(other);

        vm.expectEmit(true, true, false, false, address(redeemer));
        emit Redeemer.AirdropAdminSet(feeSink, other);
        vm.prank(feeSink);
        redeemer.setAirdropAdmin(other);
        assertEq(redeemer.airdropAdmin(), other);

        // the old admin (and the feeSink itself, not being the admin now) cannot top up
        _mint(drop, holder, 1);
        vm.prank(feeSink);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotAirdropAdmin.selector, feeSink));
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
    }

    function test_D98_onlyAdmin_andZeroDisables() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotAirdropAdmin.selector, other));
        redeemer.topUpRange(drop, address(stock), 1, 1, AMT);

        vm.prank(feeSink);
        redeemer.setAirdropAdmin(address(0)); // K11: off
        assertEq(redeemer.airdropAdmin(), address(0));
        vm.prank(feeSink);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotAirdropAdmin.selector, feeSink));
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));

        vm.prank(feeSink);
        redeemer.setAirdropAdmin(feeSink); // Treasury can turn it back on
        stock.mint(feeSink, AMT);
        vm.prank(feeSink);
        stock.approve(address(redeemer), AMT);
        vm.prank(feeSink);
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        assertEq(redeemer.topUpStockOf(drop, 1), AMT);
    }

    // ------------------------------------------------------------ list / range

    function test_D98_topUp_list_creditsEachAndPullsExactTotal() public whenBuilt {
        _mint(drop, holder, 3);
        uint256 b1 = _backing(drop, 1);
        uint256 b3 = _backing(drop, 3);
        uint256[] memory ids = new uint256[](3);
        uint256[] memory amts = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (1, 3, 1); // a repeated id sums
        (amts[0], amts[1], amts[2]) = (AMT, 2 * AMT, 5);
        uint256 total = 3 * AMT + 5;
        _fundAdmin(total + 7); // a surplus allowance is not spent
        uint256 bookedBefore = redeemer.booked(creator, address(stock));

        vm.expectEmit(true, true, false, true, address(redeemer));
        emit Redeemer.ToppedUp(drop, 1, AMT);
        vm.expectEmit(true, true, false, true, address(redeemer));
        emit Redeemer.ToppedUp(drop, 3, 2 * AMT);
        vm.expectEmit(true, true, false, true, address(redeemer));
        emit Redeemer.ToppedUp(drop, 1, 5);
        vm.expectEmit(true, true, true, true, address(redeemer));
        emit Redeemer.TopUpBatch(drop, address(stock), feeSink, total, 3, 0);
        vm.prank(feeSink);
        redeemer.topUp(drop, address(stock), ids, amts);

        assertEq(redeemer.topUpStockOf(drop, 1), AMT + 5);
        assertEq(redeemer.topUpStockOf(drop, 3), 2 * AMT);
        assertEq(redeemer.topUpStockOf(drop, 2), 0);
        assertEq(_backing(drop, 1), b1 + AMT + 5);
        assertEq(_backing(drop, 3), b3 + 2 * AMT);
        assertEq(stock.balanceOf(feeSink), 7, "exactly total pulled");
        assertEq(redeemer.booked(creator, address(stock)), bookedBefore + total);
        assertEq(redeemer.mintBackingOutstanding(drop, address(stock)), 3 * MINT_BACKING, "mint rows untouched");
        _assertLedger();
    }

    /// K4: redeemed and stranded tokens are skipped, only the open ones' total is pulled.
    function test_D98_topUpRange_skipsRedeemedAndStranded() public whenBuilt {
        _mint(drop, holder, 3);
        vm.startPrank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1); // redeemed
        I721(drop).transferFrom(holder, address(redeemer), 2); // stranded (D27), not yet burned
        vm.stopPrank();
        _fundAdmin(3 * AMT);

        vm.expectEmit(true, true, false, true, address(redeemer));
        emit Redeemer.TopUpSkipped(drop, 1, 1);
        vm.expectEmit(true, true, false, true, address(redeemer));
        emit Redeemer.TopUpSkipped(drop, 2, 2);
        vm.expectEmit(true, true, false, true, address(redeemer));
        emit Redeemer.ToppedUp(drop, 3, AMT);
        vm.expectEmit(true, true, true, true, address(redeemer));
        emit Redeemer.TopUpBatch(drop, address(stock), feeSink, AMT, 1, 2);
        vm.prank(feeSink);
        redeemer.topUpRange(drop, address(stock), 1, 3, AMT);

        assertEq(redeemer.topUpStockOf(drop, 1), 0);
        assertEq(redeemer.topUpStockOf(drop, 2), 0);
        assertEq(redeemer.topUpStockOf(drop, 3), AMT);
        assertEq(stock.balanceOf(feeSink), 2 * AMT, "skipped ones not pulled");
        _assertLedger();
    }

    function test_D98_topUp_listSkipsClosed() public whenBuilt {
        _mint(drop, holder, 2);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        _fundAdmin(2 * AMT);
        vm.prank(feeSink);
        redeemer.topUp(drop, address(stock), _ids(1, 2), _ids(AMT, AMT));
        assertEq(redeemer.topUpStockOf(drop, 1), 0);
        assertEq(redeemer.topUpStockOf(drop, 2), AMT);
        assertEq(stock.balanceOf(feeSink), AMT);
    }

    function test_D98_allClosed_reverts() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        _fundAdmin(AMT);
        vm.startPrank(feeSink);
        vm.expectRevert(Redeemer.NothingToTopUp.selector);
        redeemer.topUpRange(drop, address(stock), 1, 1, AMT);
        vm.expectRevert(Redeemer.NothingToTopUp.selector);
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        vm.stopPrank();
    }

    function test_D98_validation() public whenBuilt {
        _mint(drop, holder, 2);
        _fundAdmin(10 * AMT);
        vm.startPrank(feeSink);
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUp(drop, address(stock), new uint256[](0), new uint256[](0));
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUp(drop, address(stock), _ids(1, 2), _one(AMT));
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUp(drop, address(stock), _ids(1, 2), _ids(AMT, 0));
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotMinted.selector, drop, 3));
        redeemer.topUp(drop, address(stock), _ids(1, 3), _ids(AMT, AMT));
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotMinted.selector, drop, 0));
        redeemer.topUp(drop, address(stock), _one(0), _one(AMT));

        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUpRange(drop, address(stock), 0, 2, AMT);
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUpRange(drop, address(stock), 2, 1, AMT);
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUpRange(drop, address(stock), 1, 2, 0);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotMinted.selector, drop, 3));
        redeemer.topUpRange(drop, address(stock), 1, 3, AMT);

        // P16: every id must hold the named stock; a stock the drop does not hold is BadTopUp.
        address foreign = makeAddr("foreign-stock");
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUp(drop, foreign, _one(1), _one(AMT));
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUpRange(drop, foreign, 1, 2, AMT);

        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotRegistered.selector, other));
        redeemer.topUpRange(other, address(stock), 1, 1, AMT); // also every 1155 (D22: no backing)
        vm.stopPrank();
        assertEq(stock.balanceOf(feeSink), 10 * AMT, "nothing pulled");
    }

    // ------------------------------------------------------------ close paths

    function test_D98_redeem_paysMintRoyaltyAndTopUp() public whenBuilt {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 1 ether);
        redeemer.harvestAndConvert(drop, 1, _route());
        uint256 mintShare = redeemer.mintStockOf(drop, 1);
        uint256 rs = redeemer.royaltyStock(drop, 1);
        assertGt(rs, 0);
        _fundAdmin(AMT);
        vm.prank(feeSink);
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        assertEq(_backing(drop, 1), mintShare + rs + AMT);

        vm.expectEmit(true, true, true, true, address(redeemer));
        emit Redeemer.RedeemedStock(drop, 1, holder, address(stock), mintShare + rs + AMT, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), mintShare + rs + AMT);
        assertEq(redeemer.topUpStockOf(drop, 1), 0);
        assertEq(_backing(drop, 1), 0);
        _assertLedger();
    }

    /// R-2: a blocked holder's topped-up stock defers to claimableStock with the rest.
    function test_D98_redeem_blockedHolder_topUpDeferred() public whenBuilt {
        _mint(drop, holder, 1);
        _fundAdmin(AMT);
        vm.prank(feeSink);
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        stock.setBlocked(holder, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(redeemer.claimableStock(drop, address(stock), holder), MINT_BACKING + AMT);
        _assertLedger();
    }

    /// D27: a stranded token's topped-up stock goes to the creator, like the rest of its backing.
    function test_D98_burnStranded_topUpToCreator() public whenBuilt {
        _mint(drop, holder, 1);
        _fundAdmin(AMT);
        vm.prank(feeSink);
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        uint256 cs = redeemer.creatorStock(drop, address(stock));
        vm.prank(holder);
        I721(drop).transferFrom(holder, address(redeemer), 1);
        redeemer.burnStranded(drop, 1);
        assertEq(redeemer.creatorStock(drop, address(stock)), cs + MINT_BACKING + AMT);
        assertEq(redeemer.topUpStockOf(drop, 1), 0);
        _assertLedger();
    }

    // ------------------------------------------------------------ variants (K10, D79)

    function test_D98_freeDrop_and_zeroBackingDrop_allowed() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 0;
        vm.prank(creator);
        address free = controller.createDrop(p);
        p = _params();
        p.backingBps = 0;
        vm.prank(creator);
        address zero = controller.createDrop(p);
        _mint(free, holder, 1);
        _mint(zero, holder, 1);
        assertEq(_backing(free, 1), 0);
        assertEq(_backing(zero, 1), 0);
        _fundAdmin(2 * AMT);
        vm.startPrank(feeSink);
        redeemer.topUp(free, address(stock), _one(1), _one(AMT));
        redeemer.topUpRange(zero, address(stock), 1, 1, AMT);
        vm.stopPrank();
        assertEq(_backing(free, 1), AMT);
        assertEq(_backing(zero, 1), AMT);
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), redeemer.booked(creator, address(stock)));
    }

    // ------------------------------------------------------------ B20 failures (A3)

    function test_D98_blockedOrPaused_reverts_ledgerUnchanged() public whenBuilt {
        _mint(drop, holder, 1);
        _fundAdmin(AMT);
        uint256 bookedBefore = redeemer.booked(creator, address(stock));
        address w = redeemer.walletOf(creator);

        stock.setBlocked(feeSink, true);
        vm.prank(feeSink);
        vm.expectRevert(abi.encodeWithSelector(MockB20.Blocked.selector, feeSink));
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        stock.setBlocked(feeSink, false);

        stock.setBlocked(w, true);
        vm.prank(feeSink);
        vm.expectRevert(abi.encodeWithSelector(MockB20.Blocked.selector, w));
        redeemer.topUpRange(drop, address(stock), 1, 1, AMT);
        stock.setBlocked(w, false);

        stock.setPaused(true);
        vm.prank(feeSink);
        vm.expectRevert(MockB20.Paused.selector);
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        stock.setPaused(false);

        assertEq(redeemer.topUpStockOf(drop, 1), 0);
        assertEq(redeemer.booked(creator, address(stock)), bookedBefore);
        assertEq(stock.balanceOf(feeSink), AMT);
    }

    /// A short arrival reverts even when an unbooked donation in the wallet would cover
    /// `_book`'s balance check: the rows must never exceed what this top-up brought.
    function test_D98_shortArrival_reverts_evenWithDonation() public whenBuilt {
        _mint(drop, holder, 1);
        address w = redeemer.walletOf(creator);
        stock.mint(w, 10 * AMT); // donation: booked nowhere
        _fundAdmin(AMT);
        stock.setTransferFee(1);
        vm.prank(feeSink);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.Unbacked.selector, creator, address(stock), AMT - 1, AMT));
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
    }

    function test_D98_noAllowance_reverts() public whenBuilt {
        _mint(drop, holder, 1);
        stock.mint(feeSink, AMT);
        vm.prank(feeSink);
        vm.expectRevert(); // ERC20InsufficientAllowance
        redeemer.topUp(drop, address(stock), _one(1), _one(AMT));
        assertEq(redeemer.topUpStockOf(drop, 1), 0);
    }

    // ------------------------------------------------------------ fuzz

    /// Any mix of open / redeemed / stranded tokens: pulled == Σ open × perToken, ledger whole.
    function testFuzz_D98_rangeMix(uint8 closedMask, uint64 perToken) public whenBuilt {
        vm.assume(perToken != 0);
        _mint(drop, holder, 5);
        uint256 open;
        vm.startPrank(holder);
        for (uint256 id = 1; id <= 5; id++) {
            uint256 m = (closedMask >> (2 * (id - 1))) & 3;
            if (id == 5) m = 0; // keep one open so the call succeeds
            if (m == 1) I721(drop).safeTransferFrom(holder, address(redeemer), id);
            else if (m == 2) I721(drop).transferFrom(holder, address(redeemer), id);
            else open++;
        }
        vm.stopPrank();
        _fundAdmin(uint256(perToken) * 5);
        vm.recordLogs();
        vm.prank(feeSink);
        redeemer.topUpRange(drop, address(stock), 1, 5, perToken);
        assertEq(stock.balanceOf(feeSink), uint256(perToken) * (5 - open));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 topped;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == Redeemer.ToppedUp.selector) topped++;
        }
        assertEq(topped, open);
        _assertLedger();
    }
}
