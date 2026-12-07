// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";

/// R1.1 / R-T5: replays test/fixtures/reveal-cases.json (written by the independent TS reference
/// simulator reveal-cases.gen.ts) against YolkoDrop. Same supply, stride, drop address, chain id,
/// mint blocks and target-block hashes → the same position for every id.
contract MintRevealCasesTest is Test {
    address controller = makeAddr("controller");
    address minter = makeAddr("minter");
    YolkoDrop impl;
    string json;

    function setUp() public {
        impl = new YolkoDrop(controller, minter, makeAddr("redeemer"), keccak256("p"));
        json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/reveal-cases.json"));
    }

    function _key(uint256 i, string memory field) internal pure returns (string memory) {
        return string.concat(".cases[", vm.toString(i), "].", field);
    }

    function _setHashes(uint256[] memory blocks, bytes32[] memory hashes) internal {
        uint256 now_ = vm.getBlockNumber();
        for (uint256 j; j < blocks.length; j++) {
            if (blocks[j] < now_ && now_ - blocks[j] <= 256) vm.setBlockhash(blocks[j], hashes[j]);
        }
    }

    function test_RT5_casesMatchReferenceSimulator() public {
        uint256 cases;
        while (vm.keyExistsJson(json, string.concat(".cases[", vm.toString(cases), "]"))) cases++;
        assertEq(cases, 5);
        for (uint256 i; i < cases; i++) {
            uint256 snap = vm.snapshotState();
            vm.chainId(vm.parseJsonUint(json, _key(i, "chainId")));
            address dropAddr = vm.parseJsonAddress(json, _key(i, "drop"));
            vm.etch(
                dropAddr,
                abi.encodePacked(
                    hex"363d3d373d3d3d363d73", address(impl), hex"5af43d82803e903d91602b57fd5bf3"
                )
            );
            YolkoDrop d = YolkoDrop(dropAddr);
            uint256 n = vm.parseJsonUint(json, _key(i, "n"));
            uint256 k = vm.parseJsonUint(json, _key(i, "k"));
            vm.prank(controller);
            d.initialize("C", "C", "ipfs://c/", "ipfs://c", uint64(n), 0, address(this), uint8(k));

            uint256[] memory mintBlocks = vm.parseJsonUintArray(json, _key(i, "mintBlocks"));
            uint256[] memory mintQtys = vm.parseJsonUintArray(json, _key(i, "mintQtys"));
            uint256[] memory hashBlocks = vm.parseJsonUintArray(json, _key(i, "hashBlocks"));
            bytes32[] memory hashes = vm.parseJsonBytes32Array(json, _key(i, "hashes"));
            uint256[] memory want = vm.parseJsonUintArray(json, _key(i, "positions"));

            for (uint256 j; j < mintBlocks.length; j++) {
                vm.roll(mintBlocks[j]);
                _setHashes(hashBlocks, hashes); // mint-internal reveals read the case's hashes
                vm.prank(minter);
                d.mint(address(this), mintQtys[j]);
            }
            vm.roll(mintBlocks[mintBlocks.length - 1] + 2);
            _setHashes(hashBlocks, hashes);
            while (d.revealedUpTo() < want.length) {
                assertGt(d.reveal(100), 0, "progress");
            }
            for (uint256 id = 1; id <= want.length; id++) {
                assertEq(d.positionOf(id), want[id - 1], string.concat("case ", vm.toString(i), " id ", vm.toString(id)));
            }
            vm.revertToState(snap);
        }
    }
}
