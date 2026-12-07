// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721, IPRBalance} from "../utils/Backed721Setup.sol";
import {DropController} from "../../src/DropController.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";

/// D101 ((internal doc)): a creator on
/// YolkoMinter.feeWaiverOf (set by feeWaiverAdmin, named by the Treasury) may create a drop
/// with noMintFee; the waiver is read at create and fixed in the Sale. Everyone else pays
/// MINT_FEE × qty to the Treasury, as in D92 (FlatFee.t.sol stays unchanged).
contract OptionalFeeTest is Backed721Setup {
    address alice = makeAddr("alice");
    address team = makeAddr("team");
    address outsider = makeAddr("outsider");
    address admin2 = makeAddr("fee-admin-2");
    address constant UNREAD_POOL = address(0xdEaD);

    event FeeWaiverSet(address indexed creator, bool on);
    event FeeWaiverAdminSet(address indexed prev, address indexed next);
    event StockMinted(
        address indexed drop,
        address indexed to,
        address indexed payer,
        uint256 firstTokenId,
        uint256 qty,
        uint8 payAsset,
        uint256 paid,
        uint256 fee
    );

    function setUp() public {
        _setUpStack();
    }

    // ------------------------------------------------------------ admin (K6)

    function test_admin_startsAsTreasury() public view {
        assertEq(minter.feeWaiverAdmin(), treasury);
    }

    function test_setFeeWaiver_onlyAdmin() public {
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotFeeWaiverAdmin.selector, outsider));
        minter.setFeeWaiver(team, true);

        vm.expectEmit(true, false, false, true, address(minter));
        emit FeeWaiverSet(team, true);
        vm.prank(treasury);
        minter.setFeeWaiver(team, true);
        assertTrue(minter.feeWaiverOf(team));
    }

    function test_setFeeWaiverAdmin_onlyTreasury() public {
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotTreasury.selector, outsider));
        minter.setFeeWaiverAdmin(admin2);

        vm.expectEmit(true, true, false, false, address(minter));
        emit FeeWaiverAdminSet(treasury, admin2);
        vm.prank(treasury);
        minter.setFeeWaiverAdmin(admin2);
        assertEq(minter.feeWaiverAdmin(), admin2);

        // The new admin manages the list; the Treasury itself no longer does (it re-names).
        vm.prank(admin2);
        minter.setFeeWaiver(team, true);
        vm.prank(treasury);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotFeeWaiverAdmin.selector, treasury));
        minter.setFeeWaiver(team, false);
    }

    /// Admin 0 freezes the list: nobody can change it, existing entries stay valid.
    function test_adminZero_freezesList() public {
        _waive(team);
        vm.prank(treasury);
        minter.setFeeWaiverAdmin(address(0));
        vm.prank(address(0));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotFeeWaiverAdmin.selector, address(0)));
        minter.setFeeWaiver(team, false);
        assertTrue(minter.feeWaiverOf(team));
        _createAs(team, _waivedParams(PRICE_USDC)); // still allowed
    }

    // @matrix A-56 D-31
    /// The freeze is the Treasury's to undo: naming an admin again re-opens the list
    /// (behaviour pinned, test sprint F1.3).
    function test_adminZero_treasuryReopens() public {
        _waive(team);
        vm.prank(treasury);
        minter.setFeeWaiverAdmin(address(0));
        assertEq(minter.feeWaiverAdmin(), address(0));
        vm.prank(treasury);
        minter.setFeeWaiverAdmin(admin2);
        assertEq(minter.feeWaiverAdmin(), admin2);
        vm.prank(admin2);
        minter.setFeeWaiver(team, false);
        assertFalse(minter.feeWaiverOf(team));
    }

    // ------------------------------------------------------------ create (a), (e)

    /// (a) not listed + noMintFee: the whole createDrop reverts, no half-made drop.
    function test_create_notListed_reverts() public {
        DropController.DropParams memory p = _waivedParams(PRICE_USDC);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotFeeWaiver.selector, outsider));
        controller.createDrop(p);
    }

    /// (e) delisting does not touch an existing waived drop; a new waived create reverts.
    function test_delist_keepsExistingDrop() public {
        _waive(team);
        address dr = _createAs(team, _waivedParams(PRICE_USDC));
        vm.prank(treasury);
        minter.setFeeWaiver(team, false);
        assertTrue(minter.saleOf(dr).feeWaived);
        assertEq(minter.feeOf(dr, 3), 0);
        _mintUsdc(dr, 1, 0);
        assertEq(IPRBalance(pr).balanceOf(treasury), 0);

        DropController.DropParams memory p = _waivedParams(PRICE_USDC);
        vm.prank(team);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotFeeWaiver.selector, team));
        controller.createDrop(p);
    }

    // ------------------------------------------------------------ mint (b), (c), (d), (g), (i)

    /// (b)+(i) USDC path, priced: msg.value 0, no Deposit, StockMinted.fee = 0.
    function test_waived_usdc_priced() public {
        _waive(team);
        address dr = _createAs(team, _waivedParams(PRICE_USDC));
        usdcT.mint(alice, 2 * PRICE_USDC);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectEmit(true, true, true, true, address(minter));
        emit StockMinted(dr, alice, alice, 1, 2, 1, 2 * PRICE_USDC, 0);
        YolkoMinter.Minted memory m = minter.mintWithUsdc(dr, 2, alice, _legs());
        vm.stopPrank();
        assertEq(_sum(m.stockIn), 2 * MINT_STOCK);
        assertEq(IPRBalance(pr).balanceOf(treasury), 0, "no fee");
        assertEq(address(minter).balance, 0);
    }

    /// (b) USDC permit path: same fee rule.
    function test_waived_usdcPermit_priced() public {
        _waive(team);
        address dr = _createAs(team, _waivedParams(PRICE_USDC));
        usdcT.mint(alice, PRICE_USDC);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max); // R-7: a dead permit is ignored
        minter.mintWithUsdcPermit(dr, 1, alice, _legs(), YolkoMinter.Permit(0, 0, 0, 0, 0));
        vm.stopPrank();
        assertEq(IPRBalance(pr).balanceOf(treasury), 0);
    }

    /// (b) free + waived (K4): nothing paid but gas, both paths.
    function test_waived_free_bothPaths() public {
        _waive(team);
        address dr = _createAs(team, _waivedParams(0));
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        uint256 id = minter.mintWithUsdc(dr, 1, alice, _legs1(UNREAD_POOL, 0)).firstTokenId;
        uint256 id2 = minter.mintWithEth(dr, 1, alice, UNREAD_POOL, _legs1(UNREAD_POOL, 0)).firstTokenId;
        vm.stopPrank();
        assertEq(I721(dr).ownerOf(id), alice);
        assertEq(I721(dr).ownerOf(id2), alice);
        assertEq(alice.balance, 1 ether);
        assertEq(IPRBalance(pr).balanceOf(treasury), 0);
        assertEq(redeemer.mintStockOf(dr, id), 0);
    }

    /// (c) USDC path on a waived drop: sending the old fee is WrongFee (exact, never kept).
    function test_waived_usdc_oldFee_reverts() public {
        _waive(team);
        address dr = _createAs(team, _waivedParams(PRICE_USDC));
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.WrongFee.selector, REWARD, 0));
        minter.mintWithUsdc{value: REWARD}(dr, 1, alice, _legs());
        vm.stopPrank();
    }

    /// (c) ETH path on a waived free drop: the old fee is budget and comes back.
    function test_waived_eth_oldFee_refunded() public {
        _waive(team);
        address dr = _createAs(team, _waivedParams(0));
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        minter.mintWithEth{value: REWARD}(dr, 1, alice, UNREAD_POOL, _legs1(UNREAD_POOL, 0));
        assertEq(alice.balance, 1 ether);
        assertEq(IPRBalance(pr).balanceOf(treasury), 0);
    }

    /// (g) ETH path, priced + waived: msg.value is only the budget, the rest refunded;
    /// msg.value 0 on a priced drop is WrongFee (a budget is required).
    function test_waived_eth_priced_budgetOnly() public {
        _waive(team);
        address dr = _createAs(team, _waivedParams(PRICE_USDC));
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.WrongFee.selector, 0, 0));
        minter.mintWithEth(dr, 1, alice, address(ethPool), _legs());

        vm.prank(alice);
        YolkoMinter.Minted memory m = minter.mintWithEth{value: 0.5 ether}(dr, 1, alice, address(ethPool), _legs());
        assertGt(m.paid, 0);
        assertEq(alice.balance, 1 ether - m.paid, "only the swap's wei spent");
        assertEq(IPRBalance(pr).balanceOf(treasury), 0);
        assertEq(address(minter).balance, 0);
    }

    /// (d) a listed creator that does not opt out: D92 unchanged.
    function test_listed_noOptOut_paysFee() public {
        _waive(team);
        address dr = _createAs(team, _params());
        assertFalse(minter.saleOf(dr).feeWaived);
        assertEq(minter.feeOf(dr, 2), 2 * REWARD);
        _mintUsdc(dr, 2, 2 * REWARD);
        assertEq(IPRBalance(pr).balanceOf(treasury), 2 * REWARD);
    }

    /// (i) a paid mint reports its fee in StockMinted.
    function test_paid_stockMintedCarriesFee() public {
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, REWARD);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectEmit(true, true, true, true, address(minter));
        emit StockMinted(drop, alice, alice, 1, 1, 1, PRICE_USDC, REWARD);
        minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legs());
        vm.stopPrank();
    }

    // ------------------------------------------------------------ gate (h)

    /// (h) the pass entries follow the same fee rule; the gate and its limit still hold.
    function test_waived_passEntries() public {
        (address signer, uint256 key) = makeAddrAndKey("gate-signer");
        _waive(team);
        DropController.DropParams memory p = _waivedParams(PRICE_USDC);
        p.saleStart = uint64(block.timestamp + 100);
        p.maxPerAddress = 5;
        address dr = _createAs(team, p);
        vm.prank(team);
        minter.setGate(dr, signer, uint64(block.timestamp + 1000), 1);
        vm.warp(block.timestamp + 100);

        usdcT.mint(alice, 2 * PRICE_USDC);
        vm.deal(alice, 1 ether);
        YolkoMinter.MintPass memory ps = _pass(dr, alice, key); // before expectRevert: it calls the minter
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithUsdc(dr, 1, alice, _legs());
        minter.mintWithUsdcPass(dr, 1, alice, _legs(), ps);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 2, 1));
        minter.mintWithUsdcPass(dr, 1, alice, _legs(), ps);
        vm.stopPrank();

        address bob = makeAddr("bob");
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        minter.mintWithEthPass{value: 0.5 ether}(dr, 1, bob, address(ethPool), _legs(), _pass(dr, bob, key));
        assertEq(IPRBalance(pr).balanceOf(treasury), 0);
    }

    // ------------------------------------------------------------ fuzz (j)

    /// (j) Treasury's ProtocolRewards balance grows by exactly feeOf: 0 when waived,
    /// MINT_FEE × qty otherwise; a waived create by an unlisted creator reverts.
    function testFuzz_treasuryDelta(uint8 qRaw, bool noFee, bool listed, bool viaEth) public {
        uint256 q = bound(qRaw, 1, 5);
        if (listed) _waive(team);
        DropController.DropParams memory p = noFee ? _waivedParams(PRICE_USDC) : _params();
        if (noFee && !listed) {
            vm.prank(team);
            vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotFeeWaiver.selector, team));
            controller.createDrop(p);
            return;
        }
        address dr = _createAs(team, p);
        uint256 fee = minter.feeOf(dr, q);
        assertEq(fee, noFee ? 0 : REWARD * q);
        uint256 before = IPRBalance(pr).balanceOf(treasury);
        if (viaEth) {
            vm.deal(alice, 10 ether);
            vm.prank(alice);
            minter.mintWithEth{value: fee + 5 ether}(dr, q, alice, address(ethPool), _legs());
        } else {
            _mintUsdc(dr, q, fee);
        }
        assertEq(IPRBalance(pr).balanceOf(treasury) - before, fee);
        assertEq(address(minter).balance, 0);
    }

    // ------------------------------------------------------------ helpers

    function _waive(address c) internal {
        vm.prank(treasury); // feeWaiverAdmin at deploy (K6)
        minter.setFeeWaiver(c, true);
    }

    function _waivedParams(uint128 price) internal view returns (DropController.DropParams memory p) {
        p = _params();
        p.priceUsdc = price;
        p.noMintFee = true;
    }

    function _createAs(address c, DropController.DropParams memory p) internal returns (address dr) {
        vm.prank(c);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    function _mintUsdc(address dr, uint256 q, uint256 value) internal {
        usdcT.mint(alice, PRICE_USDC * q);
        vm.deal(alice, value);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        minter.mintWithUsdc{value: value}(dr, q, alice, _legs());
        vm.stopPrank();
    }

    function _pass(address dr, address to, uint256 key) internal view returns (YolkoMinter.MintPass memory) {
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, minter.mintPassDigest(dr, to, deadline));
        return YolkoMinter.MintPass(deadline, abi.encodePacked(r, s, v));
    }
}
