// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseFork} from "./utils/BaseFork.sol";
import {Test} from "forge-std/Test.sol";

/// Faz 0 smoke: the workspace compiles and, when BASE_FORK is set, a Base fork
/// through the RPC waterfall proxy sees the live Zora 1155 factory.
contract SmokeTest is Test {
    address constant ZORA_1155_FACTORY_PROXY = 0x777777C338d93e2C7adf08D102d45CA7CC4Ed021;

    function test_baseForkSeesZoraFactory() public {
        if (!vm.envOr("BASE_FORK", false)) return;
        BaseFork.select();
        assertEq(block.chainid, 8453);
        assertGt(ZORA_1155_FACTORY_PROXY.code.length, 0);
    }
}
