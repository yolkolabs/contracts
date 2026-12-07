// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/// CR-18: the Treasury Safe becomes an immutable in the 721 impl, YolkoMinter and
/// DropController ("a wrong address is permanent"). Entry points check it before
/// broadcasting: a contract, not the deployer, answering a Safe's getThreshold().
/// FR-6: and it must be *our* Safe: `expectedOwner` among getOwners() and the threshold
/// exactly `expectedThreshold` (I6: 1-of-1). Both come from env with no default, so a
/// missing expectation fails closed. Fixtures call deploy*() directly and skip this.
library TreasuryCheck {
    error TreasuryNoCode(address treasury);
    error TreasuryIsDeployer(address treasury);
    error TreasuryNotSafe(address treasury);
    error TreasuryExpectationUnset();
    error TreasuryOwnerMissing(address treasury, address expectedOwner);
    error TreasuryThreshold(address treasury, uint256 want, uint256 got);

    function check(address treasury, address deployer, address expectedOwner, uint256 expectedThreshold) internal view {
        if (expectedOwner == address(0) || expectedThreshold == 0) revert TreasuryExpectationUnset();
        if (treasury == deployer) revert TreasuryIsDeployer(treasury);
        if (treasury.code.length == 0) revert TreasuryNoCode(treasury);
        (bool ok, bytes memory ret) = treasury.staticcall(abi.encodeWithSignature("getThreshold()"));
        if (!ok || ret.length != 32) revert TreasuryNotSafe(treasury);
        uint256 t = abi.decode(ret, (uint256));
        if (t == 0) revert TreasuryNotSafe(treasury);
        (ok, ret) = treasury.staticcall(abi.encodeWithSignature("getOwners()"));
        if (!ok || ret.length < 64) revert TreasuryNotSafe(treasury);
        address[] memory owners = abi.decode(ret, (address[]));
        bool found;
        for (uint256 i; i < owners.length; i++) {
            if (owners[i] == expectedOwner) found = true;
        }
        if (!found) revert TreasuryOwnerMissing(treasury, expectedOwner);
        if (t != expectedThreshold) revert TreasuryThreshold(treasury, expectedThreshold, t);
    }
}
