// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice D99 (P5, P25): token `id` of a drop with `k` stocks holds stock index
/// `(id - 1) % k`. A mint of `qty` tokens starting at `first` touches stock group `j`
/// `count(first, qty, k, j)` times, at ids `firstOf(first, k, j)`, + k, + 2k, ...
/// YolkoMinter (swap size) and Redeemer (ledger) compile this same code, so the two can
/// never disagree on a group (one source). `internal`: inlined, no external library call.
/// Mirror: packages/sdk/src/groups.ts (`stockIndexOf`, `stockGroupCount`), cases in test/fixtures/groups-cases.json.
library StockGroups {
    function indexOf(uint256 id, uint256 k) internal pure returns (uint256) {
        return (id - 1) % k;
    }

    /// @dev Distance from `first` to the first id of group `j` (0 .. k-1).
    function offset(uint256 first, uint256 k, uint256 j) internal pure returns (uint256) {
        return (j + k - (first - 1) % k) % k;
    }

    function firstOf(uint256 first, uint256 k, uint256 j) internal pure returns (uint256) {
        return first + offset(first, k, j);
    }

    function count(uint256 first, uint256 qty, uint256 k, uint256 j) internal pure returns (uint256) {
        uint256 off = offset(first, k, j);
        return qty > off ? (qty - off - 1) / k + 1 : 0;
    }
}
