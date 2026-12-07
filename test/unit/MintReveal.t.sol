// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {Mock2935, RevealHelpers} from "../utils/RevealHelpers.sol";

/// Per-mint delayed reveal, impl layer (plan (internal doc),
/// R-T1 a–w except n/o/p, which need the real DropController: MintRevealStack.t.sol; R-T2 fuzz).
/// A revealed drop's token gets its card from its stock class's remaining pool when the hash
/// of the block after its mint is known; reveals run in strict mint order.
contract MintRevealTest is Test {
    using Strings for uint256;

    address controller = makeAddr("controller");
    address minter = makeAddr("minter");
    address redeemer = makeAddr("redeemer");
    address creator = makeAddr("creator");
    address alice = makeAddr("alice");
    bytes32 constant PAYEE_HASH = keccak256("payee-init-code");
    string constant BASE = "ipfs://bafydir/";
    uint256 constant START = 1_000_000;

    YolkoDrop impl;
    Mock2935 history;

    function setUp() public {
        impl = new YolkoDrop(controller, minter, redeemer, PAYEE_HASH);
        history = RevealHelpers.installHistory();
        vm.roll(START);
    }

    // ------------------------------------------------------------------ helpers

    function _clone(uint64 cap, uint8 k) internal returns (YolkoDrop d) {
        d = YolkoDrop(Clones.clone(address(impl)));
        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, "ipfs://c", cap, 500, creator, k);
    }

    function _mint(YolkoDrop d, uint256 qty) internal returns (uint256 first) {
        vm.prank(minter);
        first = d.mint(alice, qty);
    }

    /// Moves to block `n` and makes every block hash in (n - 256, n) readable (salt-derived).
    function _rollWithHashes(uint256 n, uint256 salt) internal {
        vm.roll(n);
        for (uint256 b = n > 256 ? n - 256 : 1; b < n; b++) {
            vm.setBlockhash(b, RevealHelpers.hashFor(salt, b));
        }
    }

    function _positions(YolkoDrop d, uint256 upTo) internal view returns (uint256[] memory ps) {
        ps = new uint256[](upTo);
        for (uint256 id = 1; id <= upTo; id++) {
            ps[id - 1] = d.positionOf(id);
        }
    }

    /// Bijective onto 1..N, class-preserving ((pos - 1) % k == (id - 1) % k).
    function _assertValid(YolkoDrop d, uint256 upTo, uint256 n, uint256 k) internal view {
        bool[] memory seen = new bool[](n + 1);
        for (uint256 id = 1; id <= upTo; id++) {
            uint256 p = d.positionOf(id);
            assertGt(p, 0, "revealed");
            assertLe(p, n, "in range");
            assertFalse(seen[p], "unique");
            seen[p] = true;
            assertEq((p - 1) % k, (id - 1) % k, "class kept");
        }
    }

    // ------------------------------------------------------------------ a: plain drop unchanged

    function test_a_plainDrop_unchanged() public {
        YolkoDrop d = _clone(5, 0);
        assertEq(d.revealStride(), 0);
        _mint(d, 2);
        vm.roll(START + 10);
        assertEq(d.tokenURI(1), string.concat(BASE, "1"));
        assertEq(d.tokenURI(2), string.concat(BASE, "2"));
        assertEq(d.positionOf(2), 2);
        assertEq(d.positionOf(5), 5, "plain: identity also for unminted ids");
        assertEq(d.positionOf(0), 0);
        assertEq(d.positionOf(6), 0);
        vm.expectRevert(YolkoDrop.RevealDisabled.selector);
        d.reveal(10);
        (uint8 s, uint64 up, uint64 minted, uint64 head) = d.revealState();
        assertEq(s, 0);
        assertEq(up, 0);
        assertEq(minted, 2);
        assertEq(head, 0);
    }

    // ------------------------------------------------------------------ b, c, d

    function test_b_hiddenAfterMint() public {
        YolkoDrop d = _clone(10, 2);
        _mint(d, 3);
        assertEq(d.tokenURI(1), string.concat(BASE, "hidden"));
        assertEq(d.positionOf(1), 0);
        assertEq(d.positionOf(3), 0);
    }

    function test_c_sameBlock_revealsNothing() public {
        YolkoDrop d = _clone(10, 2);
        _mint(d, 3);
        assertEq(d.reveal(50), 0);
        assertEq(d.revealedUpTo(), 0);
    }

    function test_d_nextBlock_reveals_withEvents() public {
        YolkoDrop d = _clone(10, 2);
        _mint(d, 3);
        _rollWithHashes(START + 2, 1);
        vm.recordLogs();
        assertEq(d.reveal(50), 3);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 revealed;
        bool batch;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == YolkoDrop.TokenRevealed.selector) revealed++;
            if (logs[i].topics[0] == YolkoDrop.BatchMetadataUpdate.selector) {
                (uint256 from, uint256 to) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(from, 1);
                assertEq(to, 3);
                batch = true;
            }
        }
        assertEq(revealed, 3);
        assertTrue(batch);
        for (uint256 id = 1; id <= 3; id++) {
            assertEq(d.tokenURI(id), string.concat(BASE, d.positionOf(id).toString()));
        }
        _assertValid(d, 3, 10, 2);
    }

    /// Exactly at the target block the hash does not exist yet (block.number <= target).
    function test_d_atTargetBlock_stillPending() public {
        YolkoDrop d = _clone(10, 2);
        _mint(d, 1);
        vm.roll(START + 1);
        assertEq(d.reveal(50), 0);
    }

    // ------------------------------------------------------------------ e: strict order

    /// id 2's hash is readable, id 1's expired and was retargeted to a later block: id 2 waits.
    function test_e_strictOrder_laterReadyTokenWaitsForHead() public {
        YolkoDrop d = _clone(10, 1);
        _mint(d, 1); // id 1, target START+1
        vm.roll(START + 1);
        _mint(d, 1); // id 2, target START+2 (id 1 still pending: block.number == its target)
        assertEq(d.revealedUpTo(), 0);
        // Past blockhash's window; the history contract has id 2's block but not id 1's.
        vm.roll(START + 300);
        history.set(START + 2, RevealHelpers.hashFor(7, START + 2));
        assertEq(d.reveal(50), 0, "head expired: retarget, id 2 must wait");
        assertEq(d.positionOf(2), 0);
        (,,, uint64 head) = d.revealState();
        assertEq(head, START + 301);
        vm.roll(START + 302);
        vm.setBlockhash(START + 301, RevealHelpers.hashFor(7, START + 301));
        assertEq(d.reveal(50), 2, "1 then 2");
        _assertValid(d, 2, 10, 1);
    }

    /// A token whose own hash is readable does not open while an earlier token is not.
    function test_e_readyTokenBlockedByPendingHead() public {
        YolkoDrop d = _clone(10, 1);
        vm.etch(RevealHelpers.HISTORY, "");
        _mint(d, 1); // id 1, target START+1
        vm.roll(START + 300);
        _mint(d, 1); // id 2, target START+301; advance retargets id 1 to START+301
        vm.roll(START + 302);
        vm.setBlockhash(START + 301, RevealHelpers.hashFor(3, START + 301));
        // both readable now; but first check the head-blocking order with id 3 ready and head not:
        _mint(d, 1); // id 3 target START+303; this mint opens 1 and 2 (hash of START+301 known)
        assertEq(d.revealedUpTo(), 2);
        vm.roll(START + 900);
        _mint(d, 1); // id 4 target START+901; id 3 expired -> retarget, nothing opens
        assertEq(d.revealedUpTo(), 2);
        vm.roll(START + 902);
        vm.setBlockhash(START + 901, RevealHelpers.hashFor(3, START + 901));
        assertEq(d.reveal(50), 2, "3 then 4");
        _assertValid(d, 4, 10, 1);
    }

    // ------------------------------------------------------------------ f: caller independence

    function _scenario(YolkoDrop d) internal {
        _mint(d, 3); // 1..3 @START
        vm.roll(START + 1);
        _mint(d, 2); // 4..5 @START+1 (target START+2)
        vm.roll(START + 5);
        _mint(d, 1); // 6
        _mint(d, 3); // 7..9, same block: merged batch
        vm.roll(START + 9);
        _mint(d, 3); // 10..12
    }

    function test_f_resultIndependentOfCaller() public {
        uint256 M = 12;
        YolkoDrop d = YolkoDrop(Clones.cloneDeterministic(address(impl), bytes32("f")));
        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, "ipfs://c", 40, 500, creator, 4);
        uint256 snap = vm.snapshotState();

        // Path A: one at a time.
        _scenarioRolled(d);
        for (uint256 i; i < M; i++) {
            d.reveal(1);
        }
        uint256[] memory a = _positions(d, M);
        vm.revertToState(snap);

        // Path B: one batch.
        _scenarioRolled(d); // earlier mints may already have opened some (forge's default hashes)
        d.reveal(50);
        assertEq(d.revealedUpTo(), M);
        uint256[] memory b = _positions(d, M);
        vm.revertToState(snap);

        // Path C: only mint-internal advance (no reveal call at all).
        _scenarioRolled(d);
        _mint(d, 1);
        _mint(d, 1);
        assertEq(d.revealedUpTo(), M);
        uint256[] memory c = _positions(d, M);

        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)), "A == B");
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(c)), "A == C");
        _assertValid(d, M, 40, 4);
    }

    function _scenarioRolled(YolkoDrop d) internal {
        _scenario(d);
        _rollWithHashes(START + 20, 11);
    }

    // ------------------------------------------------------------------ g: mint advances 10, never its own

    function test_g_mintAdvancesTenPrevious_notOwn() public {
        YolkoDrop d = _clone(40, 3);
        _mint(d, 11);
        _rollWithHashes(START + 2, 5);
        uint256 first = _mint(d, 2); // ids 12, 13
        assertEq(first, 12);
        assertEq(d.revealedUpTo(), 10, "MINT_REVEAL_MAX");
        assertEq(d.positionOf(11), 0);
        assertEq(d.positionOf(12), 0, "own token not in its own tx");
        _mint(d, 1); // same block: opens 11 only (12, 13 target START+3)
        assertEq(d.revealedUpTo(), 11);
    }

    // ------------------------------------------------------------------ h: Meebits-style bot

    function test_h_botLearnsNothingInMintTx() public {
        Bot bot = new Bot();
        YolkoDrop impl2 = new YolkoDrop(controller, address(bot), redeemer, PAYEE_HASH);
        YolkoDrop d = YolkoDrop(Clones.clone(address(impl2)));
        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, "ipfs://c", 100, 500, creator, 4);
        // Earlier tokens are ready, so the bot's mint opens them; its own stays hidden.
        bot.mintAndLook(d, 5);
        _rollWithHashes(START + 2, 9);
        (uint256 first, uint256 pos, string memory uri, bytes32 stateHash) = bot.mintAndLook(d, 1);
        assertEq(first, 6);
        assertEq(pos, 0, "no position in the mint tx");
        assertEq(uri, string.concat(BASE, "hidden"));
        // The only drop-wide reveal state the bot sees is the same whatever its card will be.
        assertEq(stateHash, keccak256(abi.encode(uint8(4), uint64(5), uint64(6), uint64(START + 3))));
        // A bot that reverts unless it got a Legendary never succeeds: it can never tell.
        vm.expectRevert(Bot.NotRare.selector);
        bot.mintOnlyIfRare(d, 1);
    }

    // ------------------------------------------------------------------ i, j, k: hash sources

    function test_i_historyContractAfter256Blocks_sameResultAsBlockhash() public {
        YolkoDrop d = YolkoDrop(Clones.cloneDeterministic(address(impl), bytes32("i")));
        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, "ipfs://c", 20, 500, creator, 2);
        _mint(d, 4);
        bytes32 h = RevealHelpers.hashFor(42, START + 1);
        uint256 snap = vm.snapshotState();

        vm.roll(START + 2);
        vm.setBlockhash(START + 1, h);
        assertEq(d.reveal(50), 4);
        uint256[] memory viaBlockhash = _positions(d, 4);
        vm.revertToState(snap);

        vm.roll(START + 300); // blockhash(START+1) == 0 now
        assertEq(blockhash(START + 1), bytes32(0));
        history.set(START + 1, h);
        assertEq(d.reveal(50), 4);
        assertEq(keccak256(abi.encode(_positions(d, 4))), keccak256(abi.encode(viaBlockhash)));
    }

    function test_j_noHistoryCode_retargetsThenReveals() public {
        vm.etch(RevealHelpers.HISTORY, "");
        _retargetThenReveal();
    }

    function test_j_historyReverts_retargets() public {
        _retargetThenReveal(); // mock reverts: no hash stored
    }

    function test_j_historyWrongLength_retargets() public {
        history.set(START + 1, RevealHelpers.hashFor(1, START + 1));
        history.setMode(1); // 64 bytes back
        _retargetThenReveal();
    }

    function _retargetThenReveal() internal {
        YolkoDrop d = _clone(10, 2);
        _mint(d, 2);
        vm.roll(START + 300);
        vm.expectEmit(address(d));
        emit YolkoDrop.RevealRetargeted(1, uint64(START + 301));
        assertEq(d.reveal(50), 0);
        (,,, uint64 head) = d.revealState();
        assertEq(head, START + 301);
        assertEq(d.reveal(50), 0, "same block: new target not reached");
        vm.roll(START + 302);
        vm.setBlockhash(START + 301, RevealHelpers.hashFor(2, START + 301));
        assertEq(d.reveal(50), 2);
        _assertValid(d, 2, 10, 2);
    }

    function test_k_readableHash_targetNeverMoves() public {
        YolkoDrop d = _clone(10, 2);
        _mint(d, 4);
        _rollWithHashes(START + 2, 3);
        assertEq(d.reveal(1), 1);
        vm.roll(START + 200); // blockhash still readable (< 256)
        vm.setBlockhash(START + 1, RevealHelpers.hashFor(3, START + 1));
        (,,, uint64 head) = d.revealState();
        assertEq(head, START + 1);
        assertEq(d.reveal(1), 1);
        vm.roll(START + 5000); // only the history contract has it now
        history.set(START + 1, RevealHelpers.hashFor(3, START + 1));
        vm.recordLogs();
        assertEq(d.reveal(50), 2);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != YolkoDrop.RevealRetargeted.selector, "no retarget");
        }
        (,,, head) = d.revealState();
        assertEq(head, 0, "queue empty");
    }

    // ------------------------------------------------------------------ l: mint never reverts for reveal

    function test_l_lowGasMint_succeeds_revealDeferred() public {
        YolkoDrop d = _clone(100, 4);
        _mint(d, 10);
        _rollWithHashes(START + 2, 4);
        uint256 snap = vm.snapshotState();
        // Gas of a mint that reveals nothing (queue already empty in this branch).
        d.reveal(50);
        vm.prank(minter);
        uint256 g0 = gasleft();
        d.mint(alice, 1);
        uint256 plain = g0 - gasleft();
        vm.revertToState(snap);
        // Barely above the plain mint: the 10 ready tokens must not make it revert.
        for (uint256 extra = 0; extra <= 200_000; extra += 20_000) {
            uint256 s2 = vm.snapshotState();
            vm.prank(minter);
            d.mint{gas: plain + extra + 5_000}(alice, 1);
            assertEq(d.totalMinted(), 11);
            assertLe(d.revealedUpTo(), 10);
            vm.revertToState(s2);
        }
        // With ample gas it opens all ten.
        vm.prank(minter);
        d.mint{gas: 5_000_000}(alice, 1);
        assertEq(d.revealedUpTo(), 10);
    }

    // ------------------------------------------------------------------ m: burn and nonexistent

    function test_m_tokenURI_burnedAndUnminted_revert_burnedStillGetsPosition() public {
        YolkoDrop d = _clone(10, 2);
        vm.prank(minter);
        d.mint(redeemer, 3);
        vm.prank(redeemer);
        d.burn(2); // before reveal
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 2));
        d.tokenURI(2);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 4));
        d.tokenURI(4);
        _rollWithHashes(START + 2, 8);
        assertEq(d.reveal(50), 3);
        assertGt(d.positionOf(2), 0, "burned token takes its place in the order");
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 2));
        d.tokenURI(2);
        _assertValid(d, 3, 10, 2);
    }

    // ------------------------------------------------------------------ q: ERC-4906

    function test_q_supportsInterface() public {
        YolkoDrop d = _clone(5, 2);
        assertTrue(d.supportsInterface(0x49064906), "ERC-4906");
        assertTrue(d.supportsInterface(0x2a55205a), "ERC-2981");
        assertTrue(d.supportsInterface(0x80ac58cd), "ERC-721");
        assertTrue(_clone(5, 0).supportsInterface(0x49064906));
    }

    // ------------------------------------------------------------------ r: degenerate sizes

    function test_r_N1_k1() public {
        YolkoDrop d = _clone(1, 1);
        _mint(d, 1);
        _rollWithHashes(START + 2, 1);
        assertEq(d.reveal(5), 1);
        assertEq(d.positionOf(1), 1);
        assertEq(d.tokenURI(1), string.concat(BASE, "1"));
    }

    function test_r_kEqualsN_identity() public {
        YolkoDrop d = _clone(7, 7);
        _mint(d, 7);
        _rollWithHashes(START + 2, 1);
        assertEq(d.reveal(50), 7);
        for (uint256 id = 1; id <= 7; id++) {
            assertEq(d.positionOf(id), id, "one card per class");
        }
    }

    function test_r_k1_wholePool() public {
        YolkoDrop d = _clone(50, 1);
        _mint(d, 50);
        _rollWithHashes(START + 2, 1);
        assertEq(d.reveal(50), 50);
        _assertValid(d, 50, 50, 1);
    }

    function test_r_fullDrop1000_k16() public {
        YolkoDrop d = _clone(1000, 16);
        for (uint256 i; i < 10; i++) {
            _mint(d, 100);
            vm.roll(vm.getBlockNumber() + 3);
        }
        _rollWithHashes(vm.getBlockNumber() + 2, 77);
        while (d.revealedUpTo() < 1000) {
            assertGt(d.reveal(100), 0, "progress");
        }
        _assertValid(d, 1000, 1000, 16);
    }

    // ------------------------------------------------------------------ s: seeds differ

    function test_s_seedsDifferByDropAndId() public {
        YolkoDrop a = _clone(1000, 1);
        YolkoDrop b = _clone(1000, 1);
        _mint(a, 3);
        _mint(b, 3);
        _rollWithHashes(START + 2, 1);
        a.reveal(5);
        b.reveal(5);
        bool differ;
        for (uint256 id = 1; id <= 3; id++) {
            if (a.positionOf(id) != b.positionOf(id)) differ = true;
        }
        assertTrue(differ, "same hash, different drops");
        assertTrue(a.positionOf(1) != a.positionOf(2) && a.positionOf(2) != a.positionOf(3));
    }

    // ------------------------------------------------------------------ t: partial sale

    function test_t_partialSale_unsoldStayInPool() public {
        YolkoDrop d = _clone(30, 4);
        _mint(d, 9);
        _rollWithHashes(START + 2, 6);
        assertEq(d.reveal(50), 9);
        _assertValid(d, 9, 30, 4);
        assertEq(d.reveal(50), 0, "nothing left to open");
    }

    // ------------------------------------------------------------------ u, v: batches and state

    function test_u_v_batchBoundaries_andRevealState() public {
        YolkoDrop d = _clone(30, 3);
        _mint(d, 3); // 1..3 target START+1
        vm.roll(START + 1); // batch 1 pending (block.number == target), so these mints open nothing
        _mint(d, 3); // 4..6 target START+2
        _mint(d, 1); // 7 merged
        (uint8 s, uint64 up, uint64 minted, uint64 head) = d.revealState();
        assertEq(s, 3);
        assertEq(up, 0);
        assertEq(minted, 7);
        assertEq(head, START + 1);
        _rollWithHashes(START + 2, 2); // START+1 ready, START+2 not
        assertEq(d.reveal(2), 2);
        (,,, head) = d.revealState();
        assertEq(head, START + 1, "id 3 still in batch 1");
        assertEq(d.reveal(50), 1, "stops at batch 2 (pending)");
        (, up,, head) = d.revealState();
        assertEq(up, 3);
        assertEq(head, START + 2);
        _rollWithHashes(START + 3, 2);
        assertEq(d.reveal(50), 4);
        (, up,, head) = d.revealState();
        assertEq(up, 7);
        assertEq(head, 0);
        _assertValid(d, 7, 30, 3);
    }

    function test_w_revealZero() public {
        YolkoDrop d = _clone(10, 2);
        _mint(d, 2);
        _rollWithHashes(START + 2, 1);
        assertEq(d.reveal(0), 0);
        assertEq(d.revealedUpTo(), 0);
    }

    // ------------------------------------------------------------------ p (impl part)

    function test_p_initializeEmitsRevealEnabled_onlyWhenOn() public {
        YolkoDrop d = YolkoDrop(Clones.clone(address(impl)));
        vm.expectEmit(address(d));
        emit YolkoDrop.RevealEnabled(5);
        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, "ipfs://c", 10, 500, creator, 5);

        YolkoDrop e = YolkoDrop(Clones.clone(address(impl)));
        vm.recordLogs();
        vm.prank(controller);
        e.initialize("Drop", "DRP", BASE, "ipfs://c", 10, 500, creator, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != YolkoDrop.RevealEnabled.selector);
        }
    }

    // ------------------------------------------------------------------ R-T2 fuzz

    /// Any supply, stride and batch sequence: bijective, class-preserving, every minted id opens.
    function testFuzz_RT2_bijectiveClassPreserving(uint256 n, uint256 k, uint256 seed) public {
        n = bound(n, 1, 300); // full 1000 is test_r_fullDrop1000_k16 (1000 runs × 1000 reveals is slow)
        k = bound(k, 1, n < 16 ? n : 16);
        YolkoDrop d = _clone(uint64(n), uint8(k));
        uint256 sold = bound(uint256(keccak256(abi.encode(seed, "sold"))), 1, n);
        uint256 minted;
        uint256 i;
        while (minted < sold) {
            uint256 q = bound(uint256(keccak256(abi.encode(seed, i++))), 1, 3);
            if (q > sold - minted) q = sold - minted;
            _mint(d, q);
            minted += q;
            if (uint256(keccak256(abi.encode(seed, "roll", i))) % 3 == 0) {
                _rollWithHashes(vm.getBlockNumber() + 1 + (uint256(keccak256(abi.encode(seed, "gap", i))) % 3), seed);
            }
        }
        _rollWithHashes(vm.getBlockNumber() + 2, seed);
        while (d.revealedUpTo() < minted) {
            assertGt(d.reveal(64), 0, "progress"); // mints may already have opened some
        }
        _assertValid(d, minted, n, k);
    }
}

/// R-T1-h: a Meebits-style minter contract. It mints and, in the same transaction, reads
/// everything the drop exposes about the token.
contract Bot {
    error NotRare();

    function mintAndLook(YolkoDrop d, uint256 qty)
        public
        returns (uint256 first, uint256 pos, string memory uri, bytes32 stateHash)
    {
        first = d.mint(address(this), qty);
        pos = d.positionOf(first);
        uri = d.tokenURI(first);
        (uint8 s, uint64 up, uint64 minted, uint64 head) = d.revealState();
        stateHash = keccak256(abi.encode(s, up, minted, head));
    }

    function mintOnlyIfRare(YolkoDrop d, uint256 qty) external {
        (, uint256 pos,,) = mintAndLook(d, qty);
        if (pos == 0 || pos % 33 != 0) revert NotRare();
    }
}
