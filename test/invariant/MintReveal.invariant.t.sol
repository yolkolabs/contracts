// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {Mock2935, RevealHelpers} from "../utils/RevealHelpers.sol";

/// R-T3 handler: random mint (qty 1–3), burn, roll (sometimes past blockhash's 256-block
/// window), history on/off and reveal(max). It is the drop's minter and redeemer. It mirrors
/// the batch queue so every RevealRetargeted can be checked against the hash it replaced.
contract RevealHandler is Test {
    uint64 public constant N = 120;
    uint8 public constant K = 7;

    YolkoDrop public drop;
    YolkoDrop public plain;
    Mock2935 public history;
    bytes32 public historyCode;
    bool public historyOn = true;

    uint64[] public firstIds;
    uint64[] public targets;
    mapping(uint256 => uint256) public seenPos;
    uint256 public retargets;
    uint256 public reveals;

    function init(YolkoDrop d, YolkoDrop p, Mock2935 h) external {
        drop = d;
        plain = p;
        history = h;
    }

    function mint(uint256 q) external {
        uint256 left = N - drop.totalMinted();
        if (left == 0) return;
        q = bound(q, 1, left < 3 ? left : 3);
        uint64 t = uint64(vm.getBlockNumber() + 1);
        uint256 first = drop.totalMinted() + 1;
        if (targets.length == 0 || targets[targets.length - 1] != t) {
            firstIds.push(uint64(first));
            targets.push(t);
        }
        vm.recordLogs();
        drop.mint(address(this), q);
        _checkRetargets();
        if (plain.totalMinted() < N) plain.mint(address(this), 1);
    }

    function burn(uint256 id) external {
        uint256 m = drop.totalMinted();
        if (m == 0) return;
        id = bound(id, 1, m);
        if (drop.balanceOf(address(this)) == 0) return;
        try drop.ownerOf(id) returns (address o) {
            if (o == address(this)) drop.burn(id);
        } catch {}
    }

    function roll(uint256 by, uint256 salt) external {
        by = bound(by, 1, 400);
        uint256 n = vm.getBlockNumber() + by;
        vm.roll(n);
        // A few recent blocks get a known hash; history keeps whatever was set before.
        for (uint256 b = n > 5 ? n - 5 : 1; b < n; b++) {
            bytes32 h = RevealHelpers.hashFor(salt, b);
            vm.setBlockhash(b, h);
            if (historyOn && uint256(h) % 2 == 0) history.set(b, h); // history knows only some blocks
        }
    }

    function toggleHistory() external {
        historyOn = !historyOn;
        if (historyOn) {
            Mock2935 m = new Mock2935();
            // keep the stored hashes: only swap the code back
            vm.etch(RevealHelpers.HISTORY, address(m).code);
        } else {
            vm.etch(RevealHelpers.HISTORY, "");
        }
    }

    function reveal(uint256 max) external {
        max = bound(max, 0, 40);
        vm.recordLogs();
        reveals += drop.reveal(max);
        _checkRetargets();
    }

    /// Every RevealRetargeted names a batch whose old target hash is unreadable from both
    /// sources at this block; the mirror then follows the new target.
    function _checkRetargets() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != YolkoDrop.RevealRetargeted.selector) continue;
            (uint256 firstId, uint64 t) = abi.decode(logs[i].data, (uint256, uint64));
            uint256 j;
            while (firstIds[j] != firstId) j++;
            assertFalse(_readable(targets[j]), "retarget only when the hash is unreadable");
            assertEq(t, vm.getBlockNumber() + 1);
            targets[j] = t;
            retargets++;
        }
        for (uint256 id = 1; id <= drop.totalMinted(); id++) {
            uint256 p = drop.positionOf(id);
            if (seenPos[id] != 0) assertEq(p, seenPos[id], "a position is written once");
            if (p != 0) seenPos[id] = p;
        }
    }

    function _readable(uint256 t) internal view returns (bool) {
        if (vm.getBlockNumber() <= t) return false;
        if (blockhash(t) != 0) return true;
        (bool ok, bytes memory ret) = RevealHelpers.HISTORY.staticcall(abi.encode(t));
        return ok && ret.length == 32 && bytes32(ret) != 0;
    }

    function batchCount() external view returns (uint256) {
        return targets.length;
    }
}

contract MintRevealInvariantTest is Test {
    RevealHandler handler;
    YolkoDrop drop;
    YolkoDrop plain;

    function setUp() public {
        vm.roll(2_000_000);
        Mock2935 h = RevealHelpers.installHistory();
        handler = new RevealHandler();
        YolkoDrop impl = new YolkoDrop(address(this), address(handler), address(handler), keccak256("p"));
        drop = YolkoDrop(Clones.clone(address(impl)));
        drop.initialize("D", "D", "ipfs://d/", "ipfs://c", handler.N(), 0, address(this), handler.K());
        plain = YolkoDrop(Clones.clone(address(impl)));
        plain.initialize("P", "P", "ipfs://p/", "ipfs://c", handler.N(), 0, address(this), 0);
        handler.init(drop, plain, h);
        targetContract(address(handler));
        bytes4[] memory sel = new bytes4[](5);
        sel[0] = RevealHandler.mint.selector;
        sel[1] = RevealHandler.burn.selector;
        sel[2] = RevealHandler.roll.selector;
        sel[3] = RevealHandler.toggleHistory.selector;
        sel[4] = RevealHandler.reveal.selector;
        targetSelector(FuzzSelector(address(handler), sel));
    }

    /// revealedUpTo <= totalMinted <= maxSupply; pos != 0 ⇔ id <= revealedUpTo; positions
    /// unique, in 1..N and in the token's stock class.
    function invariant_RT3_orderBijectionClass() public view {
        uint256 up = drop.revealedUpTo();
        uint256 m = drop.totalMinted();
        uint256 n = drop.maxSupply();
        assertLe(up, m);
        assertLe(m, n);
        uint256 k = drop.revealStride();
        bool[] memory seen = new bool[](n + 1);
        for (uint256 id = 1; id <= m; id++) {
            uint256 p = drop.positionOf(id);
            assertEq(p != 0, id <= up, "revealed exactly up to revealedUpTo");
            if (p == 0) continue;
            assertLe(p, n);
            assertFalse(seen[p], "unique");
            seen[p] = true;
            assertEq((p - 1) % k, (id - 1) % k, "class kept");
        }
    }

    /// A plain drop never carries reveal state and keeps tokenURI = base + id.
    function invariant_RT3_plainDropUntouched() public view {
        (uint8 s, uint64 up,, uint64 head) = plain.revealState();
        assertEq(s, 0);
        assertEq(up, 0);
        assertEq(head, 0);
        if (plain.totalMinted() > 0) assertEq(plain.tokenURI(1), "ipfs://p/1");
    }
}
