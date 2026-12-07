// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";

/// A holder / creator contract that, on the first ETH it receives, calls `target` with
/// `data` and records the result instead of reverting (so the outer push succeeds and the
/// test can read whether the re-entry got through). `reject` makes it refuse ETH.
contract Reenterer {
    address public target;
    bytes public data;
    bool public armed;
    bool public reject;
    bool public reentryOk;
    bytes public reentryErr;
    uint256 public received;

    function arm(address t, bytes calldata d) external {
        (target, data, armed) = (t, d, true);
    }

    function setReject(bool r) external {
        reject = r;
    }

    receive() external payable {
        require(!reject, "no eth");
        received += msg.value;
        if (!armed) return;
        armed = false;
        (reentryOk, reentryErr) = target.call(data);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
}

/// Test sprint F1.9 (S48 J/E rows): re-entry from every callback an attacker controls,
/// and a sandwiched mint pool.
///
/// Attacker-controlled callbacks in the money path: the Redeemer's ETH push to the holder
/// in `_close` (redeem), to the creator in `_payCreator` (claim), to `to` in
/// `withdrawClaimable`, and the minter's ETH refund to `msg.sender`. The drop mints with
/// `_mint` (no receiver callback) and the Redeemer's own `onERC721Received` is the only
/// 721 callback on the redeem path.
contract AdversarialTest is Backed721Setup {
    bytes4 constant REENTRY = bytes4(keccak256("ReentrancyGuardReentrantCall()"));
    uint256 constant ROYALTY = 1 ether;

    Reenterer att;
    address holder = makeAddr("holder");

    function setUp() public {
        _setUpStack();
        att = new Reenterer();
    }

    function _redeemAs(address who, uint256 id) internal {
        vm.prank(who);
        I721(drop).safeTransferFrom(who, address(redeemer), id);
    }

    function _assertBlocked() internal view {
        assertFalse(att.reentryOk(), "re-entry got through");
        assertEq(bytes4(att.reentryErr()), REENTRY, "blocked by the guard");
    }

    // ------------------------------------------------------------------ J-10: redeem path

    // @matrix J-10 E-42
    /// The holder's ETH push re-enters through the 721 callback (safeTransferFrom of a
    /// second token). The Redeemer's `onERC721Received` is guarded: the inner transfer
    /// reverts, the second token stays with its holder, the first is paid once.
    function test_J10_ethPush_reentersSafeTransfer_blocked() public {
        _mint(drop, address(att), 2);
        _payRoyalty(drop, 1, ROYALTY);
        att.arm(drop, abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", address(att), address(redeemer), 2));
        _redeemAs(address(att), 1);

        _assertBlocked();
        assertEq(I721(drop).ownerOf(2), address(att), "second token not redeemed");
        assertTrue(redeemer.redeemed(drop, 1));
        assertFalse(redeemer.redeemed(drop, 2));
        assertEq(att.received(), _rBack(ROYALTY), "the pending ETH once");
        assertEq(stock.balanceOf(address(att)), MINT_BACKING, "the mint stock once");
        assertEq(redeemer.claimable(address(att)), 0);

        // the second token redeems on its own, for its own backing only
        _redeemAs(address(att), 2);
        assertEq(stock.balanceOf(address(att)), 2 * MINT_BACKING);
        assertEq(att.received(), _rBack(ROYALTY));
    }

    // @matrix J-10 E-42
    /// Same push, re-entering `redeem` (approval path) of the same and of another token.
    function test_J10_ethPush_reentersRedeem_blocked() public {
        _mint(drop, address(att), 2);
        _payRoyalty(drop, 1, ROYALTY);
        att.arm(address(redeemer), abi.encodeCall(Redeemer.redeem, (drop, 2)));
        _redeemAs(address(att), 1);
        _assertBlocked();
        assertFalse(redeemer.redeemed(drop, 2));
        assertEq(att.received(), _rBack(ROYALTY));

        // the same token, once burned, cannot be redeemed again (outside any re-entry)
        vm.prank(address(att));
        vm.expectRevert(abi.encodeWithSignature("ERC721NonexistentToken(uint256)", uint256(1))); // burned
        redeemer.redeem(drop, 1);
    }

    // ------------------------------------------------------------------ J-09: withdraw / claim

    // @matrix J-09 E-42
    /// `withdrawClaimable` zeroes the row before the push; the push re-entering it is
    /// blocked, the ETH leaves once.
    function test_J09_withdrawClaimable_reentry_blocked() public {
        _mint(drop, address(att), 1);
        _payRoyalty(drop, 1, ROYALTY);
        att.setReject(true);
        _redeemAs(address(att), 1);
        uint256 owed = redeemer.claimable(address(att));
        assertEq(owed, _rBack(ROYALTY), "rejected push deferred");

        att.setReject(false);
        att.arm(address(redeemer), abi.encodeCall(Redeemer.withdrawClaimable, (payable(address(att)))));
        vm.prank(address(att));
        assertEq(redeemer.withdrawClaimable(payable(address(att))), owed);
        _assertBlocked();
        assertEq(att.received(), owed, "paid once");
        assertEq(redeemer.claimable(address(att)), 0);
        vm.prank(address(att));
        assertEq(redeemer.withdrawClaimable(payable(address(att))), 0, "nothing left");
    }

    // @matrix J-09 E-42
    /// A holder with deferred stock (B20 blocked it at redeem) re-enters `withdrawStock`
    /// from the ETH push of its next redeem: blocked; the row is intact and withdraws once.
    function test_J09_withdrawStock_reentry_blocked() public {
        _mint(drop, address(att), 2);
        stock.setBlocked(address(att), true);
        _redeemAs(address(att), 1);
        assertEq(redeemer.claimableStock(drop, address(stock), address(att)), MINT_BACKING, "deferred");
        stock.setBlocked(address(att), false);

        _payRoyalty(drop, 2, ROYALTY);
        att.arm(address(redeemer), abi.encodeCall(Redeemer.withdrawStock, (drop, address(stock))));
        _redeemAs(address(att), 2);
        _assertBlocked();
        assertEq(redeemer.claimableStock(drop, address(stock), address(att)), MINT_BACKING, "row intact");
        assertEq(stock.balanceOf(address(att)), MINT_BACKING, "only token 2 paid");

        vm.prank(address(att));
        assertEq(redeemer.withdrawStock(drop, address(stock)), MINT_BACKING);
        vm.prank(address(att));
        assertEq(redeemer.withdrawStock(drop, address(stock)), 0, "nothing left");
        assertEq(stock.balanceOf(address(att)), 2 * MINT_BACKING);
        assertEq(redeemer.booked(creator, address(stock)), stock.balanceOf(redeemer.walletOf(creator)), "ledger = wallet");
    }

    // @matrix J-09 E-42
    /// A creator contract re-enters `claim` from its own payout: blocked, paid once, the
    /// accrual rows are zero before the push (checks-effects).
    function test_J09_claim_reentry_blocked() public {
        address d2 = _newDrop(address(att));
        _mint(d2, holder, 1);
        _payRoyalty(d2, 1, ROYALTY);
        redeemer.harvest(d2, 1);
        uint256 owed = redeemer.accrued(d2);
        assertEq(owed, _rCreator(ROYALTY));

        address[] memory ds = _one(d2);
        att.arm(address(redeemer), abi.encodeCall(Redeemer.claim, (address(att), ds)));
        assertEq(redeemer.claim(address(att), ds), owed);
        _assertBlocked();
        assertEq(att.received(), owed, "paid once");
        assertEq(redeemer.accrued(d2), 0);
        assertEq(redeemer.accruedTotal(address(att)), 0);
        assertEq(redeemer.claimable(address(att)), 0);
        assertEq(redeemer.claim(address(att), ds), 0, "nothing left");
    }

    /// Every guarded Redeemer entry an attacker could reach from the holder's ETH push.
    function _entries() internal view returns (bytes[] memory es) {
        address[] memory ds = _one(drop);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 2;
        es = new bytes[](13);
        es[0] = abi.encodeCall(Redeemer.redeem, (drop, 2));
        es[1] = abi.encodeCall(Redeemer.withdrawClaimable, (payable(address(att))));
        es[2] = abi.encodeCall(Redeemer.withdrawClaimableUsdc, (address(att)));
        es[3] = abi.encodeCall(Redeemer.withdrawStock, (drop, address(stock)));
        es[4] = abi.encodeCall(Redeemer.claim, (creator, ds));
        es[5] = abi.encodeCall(Redeemer.harvest, (drop, 2));
        es[6] = abi.encodeCall(Redeemer.harvestAndConvert, (drop, 2, _route()));
        es[7] = abi.encodeCall(Redeemer.burnStranded, (drop, 2));
        es[8] = abi.encodeCall(Redeemer.flushFee, ());
        es[9] = abi.encodeCall(Redeemer.releaseStuckUsdc, (drop, 2));
        es[10] = abi.encodeCall(Redeemer.sweepUnattributed, (creator));
        es[11] = abi.encodeCall(Redeemer.topUp, (drop, address(stock), ids, ids));
        es[12] = abi.encodeCall(Redeemer.onERC721Received, (address(att), address(att), 2, ""));
    }

    // @matrix E-42 J-09 J-10
    /// Any guarded entry, re-entered from the redeem push, fails with the guard's error;
    /// `convertLeg` (unguarded) fails with NotSelf. Token 1 is paid exactly once.
    function testFuzz_E42_anyEntryFromRedeemPush_blocked(uint8 which) public {
        bytes[] memory es = _entries();
        _mint(drop, address(att), 2);
        _payRoyalty(drop, 1, ROYALTY);
        _payRoyalty(drop, 2, ROYALTY);
        uint256 i = uint256(which) % (es.length + 1);
        if (i == es.length) {
            att.arm(address(redeemer), abi.encodeCall(Redeemer.convertLeg, (drop, 2, _route())));
        } else {
            att.arm(address(redeemer), es[i]);
        }
        uint256 fee0 = redeemer.feeOwed();
        _redeemAs(address(att), 1);
        assertFalse(att.reentryOk(), "re-entry got through");
        bytes4 want = i == es.length ? Redeemer.NotSelf.selector : REENTRY;
        assertEq(bytes4(att.reentryErr()), want);
        assertEq(att.received(), _rBack(ROYALTY));
        assertEq(stock.balanceOf(address(att)), MINT_BACKING);
        assertEq(redeemer.pendingEth(drop, 2), 0, "token 2 not harvested by the re-entry");
        assertEq(I721(drop).ownerOf(2), address(att));
        assertEq(redeemer.feeOwed(), fee0 + _rFee(ROYALTY), "only token 1's fee");
    }

    // ------------------------------------------------------------------ minter refund

    // @matrix E-42
    /// The ETH path refunds the unspent budget to msg.sender; a payer contract re-entering
    /// any mint entry from that refund is blocked and only one token is minted.
    function test_E42_mintEthRefund_reentry_blocked() public {
        vm.deal(address(att), 2 ether);
        att.arm(
            address(minter),
            abi.encodeCall(YolkoMinter.mintWithEth, (drop, 1, address(att), address(ethPool), _legs()))
        );
        vm.prank(address(att));
        YolkoMinter.Minted memory r =
            minter.mintWithEth{value: REWARD + 1 ether}(drop, 1, address(att), address(ethPool), _legs());
        _assertBlocked();
        assertEq(I721(drop).totalMinted(), 1);
        assertEq(att.received(), 1 ether - r.paid, "refund once");
        assertEq(address(minter).balance, 0, "minter keeps no ETH");
    }

    // ------------------------------------------------------------------ permit (R-5, R-7)

    function _signPermit(uint256 key, address owner, uint256 value, uint256 deadline)
        internal
        view
        returns (YolkoMinter.Permit memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                owner,
                address(minter),
                value,
                usdcT.nonces(owner),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked("\x19\x01", usdcT.DOMAIN_SEPARATOR(), structHash)));
        return YolkoMinter.Permit(value, deadline, v, r, s);
    }

    function _insufficientAllowance(uint256 have, uint256 need) internal view returns (bytes memory) {
        return abi.encodeWithSignature(
            "ERC20InsufficientAllowance(address,uint256,uint256)", address(minter), have, need
        );
    }

    // @matrix E-23 A-16 J-05
    /// A used permit replayed (by its owner or anyone) is swallowed; the mint then needs a
    /// fresh allowance and reverts on the spent one. The owner's remaining USDC is intact.
    function test_E23_permitReplay_swallowed_allowanceSpent() public {
        (address alice, uint256 aliceKey) = makeAddrAndKey("alice");
        usdcT.mint(alice, 2 * uint256(PRICE_USDC));
        vm.deal(alice, 1 ether);
        YolkoMinter.Permit memory p = _signPermit(aliceKey, alice, PRICE_USDC, block.timestamp + 1 hours);
        vm.prank(alice);
        minter.mintWithUsdcPermit{value: REWARD}(drop, 1, alice, _legs(), p);
        assertEq(usdcT.nonces(alice), 1);
        assertEq(usdcT.allowance(alice, address(minter)), 0);

        vm.prank(alice);
        vm.expectRevert(_insufficientAllowance(0, PRICE_USDC));
        minter.mintWithUsdcPermit{value: REWARD}(drop, 1, alice, _legs(), p);
        assertEq(usdcT.balanceOf(alice), PRICE_USDC, "replay took nothing");
        assertEq(I721(drop).totalMinted(), 1);
    }

    // @matrix A-16 E-23 J-05 J-06
    /// Fuzz over the signed value, a griefer front-running the permit, and the quantity:
    /// the owner's mint succeeds iff the permit covers it, spends exactly the price, and a
    /// third party holding the same permit can never spend the owner's USDC (R-5).
    function testFuzz_A16_permitFrontRun_spendBoundedByAllowance(uint96 value_, uint8 q_, bool frontRun) public {
        (address alice, uint256 aliceKey) = makeAddrAndKey("alice");
        address bob = makeAddr("bob");
        uint256 q = bound(q_, 1, 3);
        uint256 value = bound(value_, 0, 4 * uint256(PRICE_USDC));
        uint256 pay = q * PRICE_USDC;
        usdcT.mint(alice, 4 * uint256(PRICE_USDC));
        vm.deal(alice, 1 ether);
        vm.deal(bob, 1 ether);
        YolkoMinter.Permit memory p = _signPermit(aliceKey, alice, value, block.timestamp + 1 hours);
        if (frontRun) usdcT.permit(alice, address(minter), p.value, p.deadline, p.v, p.r, p.s);

        // the third party, with alice's permit, mints for itself: bob pays (and has nothing)
        vm.prank(bob);
        vm.expectRevert(_insufficientAllowance(0, pay));
        minter.mintWithUsdcPermit{value: REWARD * q}(drop, q, bob, _legs(), p);
        // ... or for alice: still bob pays
        vm.prank(bob);
        vm.expectRevert(_insufficientAllowance(0, pay));
        minter.mintWithUsdcPermit{value: REWARD * q}(drop, q, alice, _legs(), p);
        assertEq(usdcT.balanceOf(alice), 4 * uint256(PRICE_USDC), "victim untouched");

        vm.prank(alice);
        if (value < pay) {
            vm.expectRevert(_insufficientAllowance(value, pay));
            minter.mintWithUsdcPermit{value: REWARD * q}(drop, q, alice, _legs(), p);
            assertEq(usdcT.balanceOf(alice), 4 * uint256(PRICE_USDC));
        } else {
            minter.mintWithUsdcPermit{value: REWARD * q}(drop, q, alice, _legs(), p);
            assertEq(usdcT.balanceOf(alice), 4 * uint256(PRICE_USDC) - pay, "spent exactly the price");
            assertEq(usdcT.allowance(alice, address(minter)), value - pay, "the rest of the allowance stays");
            assertEq(I721(drop).balanceOf(alice), q);
        }
        // used once: by the griefer, or by alice's own mint (a reverted mint undoes its permit)
        assertEq(usdcT.nonces(alice), frontRun || value >= pay ? 1 : 0, "the permit was used at most once");
    }

    // ------------------------------------------------------------------ J-07: sandwich

    /// The stock pool pays `bps` less stock than the feed price (an attacker pushed it).
    function _worse(uint256 bps) internal {
        _setStockPrice(1e8 * (10_000 - bps), uint256(STOCK_PRICE) / 100 * 10_000);
    }

    // @matrix J-07 E-14
    /// A pool pushed `bps` against the payer before the mint: within the registry's
    /// tolerance (100 bps, fresh feed) the leg is credited and the loss against the feed
    /// price is at most that tolerance; beyond it the group falls back to USDC and the
    /// pool gets nothing. No value is created either way.
    function testFuzz_J07_sandwichedPool_lossBoundedOrFallsBack(uint16 bps_, uint8 q_) public {
        uint256 bps = bound(bps_, 0, 9_000);
        uint256 q = bound(q_, 1, 5);
        _worse(bps);
        uint256 pay = uint256(PRICE_USDC) * q;
        uint256 fair = pay * 1e8 / (uint256(STOCK_PRICE) / 100); // stock at the feed price
        uint256 poolUsdc0 = usdcT.balanceOf(address(stockPool));
        uint256 accrued0 = redeemer.accruedUsdc(drop);
        usdcT.mint(holder, pay);
        vm.deal(holder, REWARD * q);
        vm.startPrank(holder);
        usdcT.approve(address(minter), pay);
        YolkoMinter.Minted memory r = minter.mintWithUsdc{value: REWARD * q}(drop, q, holder, _legs());
        vm.stopPrank();

        if (r.fallbackMask == 0) {
            assertLe(bps, 100, "credited only within the tolerance");
            assertGe(r.stockIn[0] * 10_000, fair * (10_000 - 100), "loss <= maxSlippageBps");
            assertLe(r.stockIn[0], fair, "never more than the feed price buys");
            assertEq(usdcT.balanceOf(address(stockPool)) - poolUsdc0, pay, "the price went to the pool");
        } else {
            assertGe(bps, 100, "falls back only beyond the tolerance");
            assertEq(r.stockIn[0], 0);
            assertEq(usdcT.balanceOf(address(stockPool)), poolUsdc0, "the attacker's pool got nothing");
            _assertMintDeferred(drop, r.firstTokenId, q, accrued0);
        }
        if (bps < 100) assertEq(r.fallbackMask, 0, "within the tolerance: credited");
        if (bps > 100) assertEq(r.fallbackMask, 1, "beyond the tolerance: falls back");
    }
}
