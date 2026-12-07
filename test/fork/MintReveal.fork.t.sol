// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {BaseFork} from "../utils/BaseFork.sol";

/// R-T4 (fork part), R-T1 i/j against Base's real EIP-2935 history contract: a token whose
/// target block left blockhash's 256-block window still opens from the history contract with
/// the chain's real block hash; past its 8191-block window the batch is retargeted.
/// Run: BASE_FORK=true forge test --match-path test/fork/MintReveal.fork.t.sol -vv (proxy on).
contract MintRevealForkTest is Test {
    address constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;
    address controller = makeAddr("controller");
    address minter = makeAddr("minter");
    bool fork;
    uint256 head;
    YolkoDrop impl;

    function setUp() public {
        fork = vm.envOr("BASE_FORK", false);
        if (!fork) return;
        BaseFork.select();
        head = vm.getBlockNumber();
        impl = new YolkoDrop(controller, minter, makeAddr("redeemer"), keccak256("p"));
    }

    function _drop() internal returns (YolkoDrop d) {
        d = YolkoDrop(Clones.clone(address(impl)));
        vm.prank(controller);
        d.initialize("F", "F", "ipfs://f/", "ipfs://c", 100, 0, address(this), 4);
    }

    /// Mints "at" block `at` (target at + 1), then returns to the fork head.
    function _mintAt(YolkoDrop d, uint256 at, uint256 qty) internal {
        vm.roll(at);
        vm.prank(minter);
        d.mint(address(this), qty);
        vm.roll(head);
    }

    /// Block 64,335,124 (= default fork block 64,338,124 - 3000) on Base, read with
    /// `cast block 64335124 -f hash` (2026-12-06). forge serves no hash for a block rolled back to.
    bytes32 constant HASH_64335124 = 0xd5c108663ae26dc6a45fa478fa0551817aab84c57a4306dcac6e363b76ddf01b;

    function test_fork_historyContract_realHash_opens() public {
        if (!fork) return vm.skip(true);
        assertGt(HISTORY.code.length, 0, "EIP-2935 deployed on Base");
        YolkoDrop d = _drop();
        uint256 t = head - 3000; // outside blockhash's window, inside history's
        _mintAt(d, t - 1, 3);
        assertEq(blockhash(t), bytes32(0), "blockhash window passed");
        (bool ok, bytes memory ret) = HISTORY.staticcall(abi.encode(t));
        assertTrue(ok && ret.length == 32);
        if (t == 64_335_124) assertEq(bytes32(ret), HASH_64335124, "history = chain's block hash");
        assertEq(d.reveal(10), 3);
        for (uint256 id = 1; id <= 3; id++) {
            assertEq((d.positionOf(id) - 1) % 4, (id - 1) % 4);
        }
    }

    function test_fork_pastHistoryWindow_retargets() public {
        if (!fork) return vm.skip(true);
        YolkoDrop d = _drop();
        uint256 t = head - 9000;
        _mintAt(d, t - 1, 2);
        (bool ok,) = HISTORY.staticcall(abi.encode(t));
        assertFalse(ok, "history reverts outside its window");
        vm.expectEmit(address(d));
        emit YolkoDrop.RevealRetargeted(1, uint64(head + 1));
        assertEq(d.reveal(10), 0);
    }
}
