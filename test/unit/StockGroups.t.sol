// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StockGroups} from "../../src/lib/StockGroups.sol";

/// P34a: exhaustive, not fuzzed. k 1..16 × every residue of `first` (and a far `first`)
/// × qty 1..1000: Σ n_j = qty, |n_i − n_j| ≤ 1, n_j matches an independent formula, the
/// group's first id carries index j. Brute force over the ids for qty ≤ 40. The shared
/// case table (test/fixtures/groups-cases.json) is a subset, also read by the Yolko source repository (groups.test.ts).
contract StockGroupsTest is Test {
    uint256 constant MAX_K = 16;
    uint256 constant MAX_QTY = 1000;

    function _scan(uint256 k, uint256 first) internal pure {
        for (uint256 qty = 1; qty <= MAX_QTY; qty++) {
            uint256 sum;
            uint256 lo = type(uint256).max;
            uint256 hi;
            for (uint256 j; j < k; j++) {
                uint256 n = StockGroups.count(first, qty, k, j);
                uint256 off = StockGroups.offset(first, k, j);
                // independent: every group gets qty / k, the first qty % k groups after `first` one more
                require(n == qty / k + (off < qty % k ? 1 : 0), "formula");
                require(StockGroups.indexOf(StockGroups.firstOf(first, k, j), k) == j, "firstOf index");
                sum += n;
                if (n < lo) lo = n;
                if (n > hi) hi = n;
            }
            require(sum == qty, "sum");
            require(hi - lo <= 1, "balance");
        }
    }

    function test_P34a_exhaustive() public {
        vm.pauseGasMetering(); // ~1.2 M group evaluations exceed the per-test gas limit
        for (uint256 k = 1; k <= MAX_K; k++) {
            for (uint256 r; r < k; r++) {
                _scan(k, r + 1); // every residue of first - 1
            }
            _scan(k, 999); // a late mint
        }
    }

    function test_P34a_bruteForceSmall() public pure {
        for (uint256 k = 1; k <= MAX_K; k++) {
            for (uint256 first = 1; first <= 2 * k + 1; first++) {
                for (uint256 qty = 1; qty <= 40; qty++) {
                    uint256[16] memory seen;
                    for (uint256 id = first; id < first + qty; id++) {
                        seen[(id - 1) % k]++;
                    }
                    for (uint256 j; j < k; j++) {
                        require(seen[j] == StockGroups.count(first, qty, k, j), "brute");
                    }
                }
            }
        }
    }

    /// The shared table: { id, k, index } rows and { first, qty, k, counts[] } rows.
    function test_P34a_sharedCases() public view {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/groups-cases.json"));
        uint256 nIdx = vm.parseJsonUint(json, ".indexCount");
        for (uint256 i; i < nIdx; i++) {
            string memory p = string.concat(".index[", vm.toString(i), "]");
            uint256 id = vm.parseJsonUint(json, string.concat(p, ".id"));
            uint256 k = vm.parseJsonUint(json, string.concat(p, ".k"));
            assertEq(StockGroups.indexOf(id, k), vm.parseJsonUint(json, string.concat(p, ".index")), "index row");
        }
        uint256 nGrp = vm.parseJsonUint(json, ".groupsCount");
        for (uint256 i; i < nGrp; i++) {
            string memory p = string.concat(".groups[", vm.toString(i), "]");
            uint256 first = vm.parseJsonUint(json, string.concat(p, ".first"));
            uint256 qty = vm.parseJsonUint(json, string.concat(p, ".qty"));
            uint256 k = vm.parseJsonUint(json, string.concat(p, ".k"));
            uint256[] memory counts = vm.parseJsonUintArray(json, string.concat(p, ".counts"));
            assertEq(counts.length, k, "row width");
            for (uint256 j; j < k; j++) {
                assertEq(StockGroups.count(first, qty, k, j), counts[j], "group row");
            }
        }
    }
}
