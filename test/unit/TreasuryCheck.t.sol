// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TreasuryCheck} from "../../script/TreasuryCheck.sol";
import {DeployL0_1155} from "../../script/DeployL0_1155.s.sol";

contract FakeSafe {
    uint256 public t;
    address[] internal owners;

    constructor(uint256 t_, address[] memory owners_) {
        t = t_;
        owners = owners_;
    }

    function getThreshold() external view returns (uint256) {
        return t;
    }

    function getOwners() external view returns (address[] memory) {
        return owners;
    }
}

/// Answers getThreshold but not getOwners.
contract ThresholdOnly {
    function getThreshold() external pure returns (uint256) {
        return 1;
    }
}

contract NotASafe {}

contract TreasuryCheckHarness {
    function check(address treasury, address deployer, address owner, uint256 threshold) external view {
        TreasuryCheck.check(treasury, deployer, owner, threshold);
    }
}

/// CR-18 (code review 2026-11-20): deploy entry points refuse a Treasury that is not a Safe.
/// FR-6 (freeze review 2, 2026-11-20): ... and a Safe that is not ours (owner, threshold).
contract TreasuryCheckTest is Test {
    TreasuryCheckHarness h = new TreasuryCheckHarness();
    address deployer = makeAddr("deployer");
    address owner = makeAddr("treasuryOwner");

    function _safe(uint256 t, address o) internal returns (address) {
        address[] memory os = new address[](1);
        os[0] = o;
        return address(new FakeSafe(t, os));
    }

    function test_CR18_eoaTreasury_reverts() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryNoCode.selector, eoa));
        h.check(eoa, deployer, owner, 1);
    }

    function test_CR18_deployerAsTreasury_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryIsDeployer.selector, deployer));
        h.check(deployer, deployer, owner, 1);
    }

    function test_CR18_contractWithoutThreshold_reverts() public {
        address c = address(new NotASafe());
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryNotSafe.selector, c));
        h.check(c, deployer, owner, 1);
    }

    function test_CR18_zeroThreshold_reverts() public {
        address c = _safe(0, owner);
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryNotSafe.selector, c));
        h.check(c, deployer, owner, 1);
    }

    function test_CR18_oneOfOneSafe_passes() public {
        h.check(_safe(1, owner), deployer, owner, 1);
    }

    function test_FR6_foreignSafe_reverts() public {
        address c = _safe(1, makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryOwnerMissing.selector, c, owner));
        h.check(c, deployer, owner, 1);
    }

    function test_FR6_wrongThreshold_reverts() public {
        address c = _safe(2, owner);
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryThreshold.selector, c, 1, 2));
        h.check(c, deployer, owner, 1);
    }

    function test_FR6_noGetOwners_reverts() public {
        address c = address(new ThresholdOnly());
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryNotSafe.selector, c));
        h.check(c, deployer, owner, 1);
    }

    function test_FR6_unsetExpectation_reverts() public {
        address c = _safe(1, owner);
        vm.expectRevert(TreasuryCheck.TreasuryExpectationUnset.selector);
        h.check(c, deployer, address(0), 1);
        vm.expectRevert(TreasuryCheck.TreasuryExpectationUnset.selector);
        h.check(c, deployer, owner, 0);
    }

    /// CR-26 (code review 2026-11-21): DeployL0_1155.run() bakes TREASURY_SAFE into the impl's
    /// immutable zoraRewardRecipient; it now runs the same check before broadcasting. Driven
    /// through runWith (what run() calls with the four env values): vm.setEnv is process-wide.
    DeployL0_1155 l0 = new DeployL0_1155();

    function test_CR26_deployL0_1155_run_eoaTreasury_reverts() public {
        address eoa = makeAddr("eoaTreasury");
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryNoCode.selector, eoa));
        l0.runWith(deployer, eoa, owner, 1);
    }

    function test_CR26_deployL0_1155_run_foreignSafe_reverts() public {
        address foreign = _safe(1, makeAddr("someoneElse"));
        vm.expectRevert(abi.encodeWithSelector(TreasuryCheck.TreasuryOwnerMissing.selector, foreign, owner));
        l0.runWith(deployer, foreign, owner, 1);
    }

    function test_CR26_deployL0_1155_run_ourSafe_deploys() public {
        address safe = _safe(1, owner);
        DeployL0_1155.L0 memory d = l0.runWith(deployer, safe, owner, 1);
        assertTrue(d.impl.code.length > 0);
    }
}
