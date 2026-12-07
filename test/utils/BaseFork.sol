// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

/// Test sprint F2.0: every Base fork opens at a pinned block (test/fixtures/fork-blocks.json)
/// so a run is repeatable and the RPC answers are cached by forge. `FORK_BLOCK=latest` forks
/// the chain head (the full release gate runs that too); `FORK_BLOCK=<n>` overrides the
/// default block. Named blocks (weekend, thanksgiving, halfday) are not overridden: their
/// point is the market state at that block.
/// Log: `fork_block key=<key> number=<n> ts=<unix>`
library BaseFork {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    string private constant BLOCKS = "test/fixtures/fork-blocks.json";

    function select() internal returns (uint256) {
        return select("default");
    }

    function select(string memory key) internal returns (uint256 forkId) {
        string memory env = vm.envOr("FORK_BLOCK", string(""));
        bool isDefault = keccak256(bytes(key)) == keccak256("default");
        if (isDefault && keccak256(bytes(env)) == keccak256("latest")) {
            forkId = vm.createSelectFork("base");
        } else {
            uint256 bn = isDefault && bytes(env).length != 0
                ? vm.parseUint(env)
                : vm.parseJsonUint(vm.readFile(BLOCKS), string.concat(".", key));
            forkId = vm.createSelectFork("base", bn);
        }
        console2.log(
            string.concat(
                "fork_block key=", key, " number=", vm.toString(block.number), " ts=", vm.toString(block.timestamp)
            )
        );
    }
}
