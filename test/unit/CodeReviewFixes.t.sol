// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";

/// Code review 2026-11-20 ((internal doc)), plan
/// (internal doc) Names carry the CR id.
contract CodeReviewFixesTest is Backed721Setup {
    address holder = makeAddr("holder");
    address other = makeAddr("other");

    function setUp() public {
        _setUpStack();
    }

    // ------------------------------------------------------------ CR-6: unminted ids

    /// Royalty sent to the payee of a not-yet-minted id converted and emitted
    /// HarvestConverted for a token the indexer had no row for (it then halted).
    function test_CR6_harvestAndConvert_unmintedId_reverts() public whenBuilt {
        _mint(drop, holder, 1); // minted = 1
        uint256[3] memory ids = [uint256(0), 2, uint256(type(uint64).max) + 5];
        for (uint256 i; i < ids.length; i++) {
            usdcT.mint(redeemer.payeeOf(drop, ids[i]), 10e6);
            vm.expectRevert(abi.encodeWithSelector(Redeemer.NotMinted.selector, drop, ids[i]));
            redeemer.harvestAndConvert(drop, ids[i], _route());
        }
    }

    function test_CR6_harvest_unmintedId_reverts() public whenBuilt {
        _mint(drop, holder, 1);
        usdcT.mint(redeemer.payeeOf(drop, 2), 10e6);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotMinted.selector, drop, 2));
        redeemer.harvest(drop, 2);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotMinted.selector, drop, 0));
        redeemer.harvest(drop, 0);
    }

    /// Royalty that reached an id's payee before the id was minted becomes that NFT's
    /// backing once it is minted (unchanged behaviour, now only reachable after the mint).
    function test_CR6_earlyRoyalty_isBackingOnceMinted() public whenBuilt {
        _mint(drop, holder, 1);
        usdcT.mint(redeemer.payeeOf(drop, 2), 300e6);
        _mint(drop, holder, 1); // id 2
        assertGt(redeemer.harvestAndConvert(drop, 2, _route()), 0);
        assertGt(redeemer.royaltyStock(drop, 2), 0);
    }

    /// CR-6 neighbour: an id that was never minted is not stranded (D91: releaseBurned is
    /// gone with the holder burn, F31; burnStranded is the only holder == 0 close).
    function test_CR6_burnStranded_outOfRange_notStranded() public whenBuilt {
        _mint(drop, holder, 1);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotStranded.selector, drop, 2));
        redeemer.burnStranded(drop, 2);
    }

    // ------------------------------------------------------------ CR-13: delisted stock

    function _delist(address feed) internal {
        registry.setStock(address(stock), YolkoRegistry.StockConfig(false, 1, 100, type(uint128).max, feed));
    }

    /// K1 (user, 2026-11-20): a delisted stock only stops new collections; existing
    /// drops keep converting royalty with the stored feed and limits.
    function test_CR13_convert_afterDelist_converts() public whenBuilt {
        _mint(drop, holder, 1);
        _delist(address(stockFeed));
        usdcT.mint(redeemer.payeeOf(drop, 1), 300e6);
        assertGt(redeemer.harvestAndConvert(drop, 1, _route()), 0);
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
    }

    /// The emergency brake: a delisted stock with its feed cleared does not convert;
    /// the backing waits as USDC (never locked).
    function test_CR13_convert_afterDelist_feedZero_failsSoft() public whenBuilt {
        _mint(drop, holder, 1);
        _delist(address(0));
        usdcT.mint(redeemer.payeeOf(drop, 1), 300e6);
        _expectConvertFailCR(abi.encodeWithSelector(Redeemer.StockNotAllowed.selector, address(stock)));
        assertEq(redeemer.pendingUsdc(drop, 1), _rBack(300e6));
    }

    function test_CR13_mint_afterDelist_continues() public whenBuilt {
        _mint(drop, holder, 1);
        _delist(address(stockFeed));
        _mint(drop, holder, 1);
        assertEq(I721(drop).ownerOf(2), holder);
    }

    function test_CR13_register_afterDelist_reverts() public whenBuilt {
        _delist(address(stockFeed));
        vm.prank(address(controller));
        vm.expectRevert(abi.encodeWithSelector(Redeemer.StockNotAllowed.selector, address(stock)));
        redeemer.register(makeAddr("d2"), creator, PRICE_USDC, 5000, 5000, 100, _one(address(stock)));
    }

    // ------------------------------------------------------------ CR-16: D36 kept

    function _claimableUsdcForHolder() internal {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        redeemer.harvest(drop, 1);
        usdcT.blacklist(holder, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(redeemer.claimableUsdc(holder), _rBack(300e6));
    }

    /// D36 (user decision): a holder whose USDC push failed withdraws to another address.
    function test_CR16_withdrawClaimableUsdc_toOtherAddress() public whenBuilt {
        _claimableUsdcForHolder();
        vm.prank(holder);
        assertEq(redeemer.withdrawClaimableUsdc(other), _rBack(300e6));
        assertEq(usdcT.balanceOf(other), _rBack(300e6));
        assertEq(redeemer.claimableUsdc(holder), 0);
        vm.prank(holder);
        assertEq(redeemer.withdrawClaimableUsdc(other), 0, "second call pays nothing");
    }

    function test_CR16_withdrawClaimableUsdc_nothingOwed_returns0() public whenBuilt {
        vm.prank(other);
        assertEq(redeemer.withdrawClaimableUsdc(other), 0);
    }

    // ------------------------------------------------------------ CR-17: unsplit live USDC

    /// USDC royalty that reached the payee while the NFT was live, but could not be split
    /// because the payee was blacklisted at redeem, keeps the live split once cleared.
    function test_CR17_unsplitLiveUsdc_redeem_holderGetsBackingShare() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6); // never harvested
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(redeemer.stuckUsdcTo(drop, 1), holder);
        usdcT.blacklist(p, false);
        uint256 acc0 = redeemer.accruedUsdc(drop);
        redeemer.releaseStuckUsdc(drop, 1); // splits live first, then pays the backing
        assertEq(usdcT.balanceOf(holder), _rBack(300e6), "holder's live backing share");
        assertEq(redeemer.accruedUsdc(drop) - acc0, _rCreator(300e6), "creator's share");
        assertEq(usdcT.balanceOf(p), 0);
        assertEq(redeemer.unsplitLiveUsdc(drop, 1), 0);
        assertEq(redeemer.stuckUsdcTo(drop, 1), address(0));
    }

    /// Same, harvest called before the release: harvest splits live, release pays.
    function test_CR17_unsplitLiveUsdc_harvestThenRelease() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        usdcT.blacklist(p, false);
        redeemer.harvest(drop, 1);
        assertEq(redeemer.pendingUsdc(drop, 1), _rBack(300e6));
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(holder), _rBack(300e6));
    }

    /// Kept + unsplit together: 300 harvested live (135 kept, R3 10%), then 100 more arrives,
    /// payee blacklisted, redeem: the holder gets 135 + 45.
    function test_CR17_keptAndUnsplit_bothToHolder() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        redeemer.harvest(drop, 1);
        usdcT.mint(p, 100e6);
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        usdcT.blacklist(p, false);
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(holder), _rBack(300e6) + _rBack(100e6));
    }

    /// holder == 0 branch (D27 stranded; F31 burn is gone, D91): both shares end with the creator.
    function test_CR17_unsplitLiveUsdc_stranded_toCreator() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).transferFrom(holder, address(redeemer), 1); // D27 stranded: holder == 0 branch
        redeemer.burnStranded(drop, 1);
        assertEq(redeemer.stuckUsdcTo(drop, 1), creator);
        usdcT.blacklist(p, false);
        uint256 c0 = usdcT.balanceOf(creator);
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(creator) - c0, _rBack(300e6), "backing share via release");
    }

    /// Still blacklisted: release reverts and nothing moves.
    function test_CR17_stillBlacklisted_releaseReverts() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        usdcT.blacklist(p, true);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.StillStuck.selector, drop, 1));
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(p), 300e6);
    }

    /// Post-burn royalty arriving after a clean close is still split post-burn (no backing).
    function test_CR17_postBurnRoyalty_unchanged() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 100e6);
        uint256 acc0 = redeemer.accruedUsdc(drop);
        redeemer.harvest(drop, 1);
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
        assertEq(redeemer.accruedUsdc(drop) - acc0, (100e6 - _rFee(100e6)));
    }

    // ------------------------------------------------------------ FR-15

    /// FR-15: inside `_close`, the harvest's creator+R3 release fails while the kept
    /// backing's release succeeds. The unsplit live part must still be owed (stuckUsdcTo),
    /// otherwise its backing slice lands in a closed token's pendingUsdc with no way out.
    function test_FR15_harvestReleaseFails_netReleases_unsplitStillOwed() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        redeemer.harvest(drop, 1); // _rBack(300e6) kept as backing
        usdcT.mint(p, 100e6); // live split: 45 backing, 45 creator, 10 R3 (D78)
        _failRelease(100e6 - _rBack(100e6)); // creator share + R3 of the 100
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        vm.clearMockedCalls();
        assertEq(usdcT.balanceOf(holder), _rBack(300e6), "kept backing paid at close");
        assertEq(redeemer.unsplitLiveUsdc(drop, 1), 100e6);
        assertEq(redeemer.stuckUsdcTo(drop, 1), holder, "unsplit part owed to holder");
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(holder), _rBack(300e6) + _rBack(100e6), "live backing share released");
        assertEq(usdcT.balanceOf(p), 0);
        assertEq(redeemer.stuckUsdcTo(drop, 1), address(0));
    }

    /// FR-15, holder == 0 branch (D27 stranded): the unsplit backing slice is owed to the creator.
    function test_FR15_stranded_harvestReleaseFails_unsplitOwedToCreator() public whenBuilt {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        usdcT.mint(p, 300e6);
        redeemer.harvest(drop, 1);
        usdcT.mint(p, 100e6);
        vm.prank(holder);
        I721(drop).transferFrom(holder, address(redeemer), 1);
        _failRelease(100e6 - _rBack(100e6)); // creator share + R3 of the 100
        redeemer.burnStranded(drop, 1);
        vm.clearMockedCalls();
        assertEq(redeemer.stuckUsdcTo(drop, 1), creator);
        uint256 c0 = usdcT.balanceOf(creator);
        redeemer.releaseStuckUsdc(drop, 1);
        assertEq(usdcT.balanceOf(creator) - c0, _rBack(100e6), "live backing share to creator");
        assertEq(usdcT.balanceOf(p), 0);
    }

    // ------------------------------------------------------------ helpers

    /// Fails only the payee -> Redeemer USDC transfer of exactly `amount`.
    function _failRelease(uint256 amount) internal {
        vm.mockCallRevert(
            address(usdcT), abi.encodeCall(usdcT.transfer, (address(redeemer), amount)), bytes("mock: release fails")
        );
    }

    function _expectConvertFailCR(bytes memory reason) internal {
        vm.recordLogs();
        assertEq(redeemer.harvestAndConvert(drop, 1, _route()), 0, "no stock out");
        bool seen;
        bytes32 topic = Redeemer.ConvertFailed.selector;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == topic) {
                seen = true;
                assertEq(abi.decode(logs[i].data, (bytes)), reason, "reason");
            }
        }
        assertTrue(seen, "ConvertFailed emitted");
    }
}

import {Vm} from "forge-std/Vm.sol";
