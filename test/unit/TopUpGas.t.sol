// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/console2.sol";
import {Backed721Setup} from "../utils/Backed721Setup.sol";

/// F7b.3 / K-04, I-41: the D98 airdrop's gas bound as assertions (S44 measured it as a spike).
/// The contract has no length cap on `topUp` / `topUpRange` (gas only); the SDK sends chunks of
/// TOPUP_CHUNK = 400 and splits any chunk whose simulation is above 90 % of the 2^24 tx cap.
/// Worst case per token: the first top-up (zero -> non-zero `topUpStockOf`), cold call.
/// Mock stock (the real B20 pull costs more; the 400-chunk leaves room for it, S44).
contract TopUpGasTest is Backed721Setup {
    uint256 constant TX_GAS_CAP = 16_777_216; // EIP-7825 on Base
    uint256 constant SDK_CEILING = TX_GAS_CAP * 9 / 10; // the Yolko source repository TOPUP_GAS_CEILING
    uint256 constant SDK_CHUNK = 400; // the Yolko source repository TOPUP_CHUNK
    address admin;

    function setUp() public {
        _setUpStack();
        address h = makeAddr("holder");
        for (uint256 i; i < SUPPLY / 100; i++) {
            _mint(drop, h, 100);
        }
        admin = redeemer.airdropAdmin();
        stock.mint(admin, type(uint128).max);
        vm.prank(admin);
        stock.approve(address(redeemer), type(uint256).max);
        vm.prank(admin);
        redeemer.topUpRange(drop, address(stock), 1, 1, 1); // creator wallet + admin slot warm
    }

    // @matrix K-04 I-41
    function test_K04_sdkChunk_rangeAndList_underCeiling() public {
        vm.prank(admin);
        redeemer.topUpRange(drop, address(stock), 2, 1 + SDK_CHUNK, 1e6);
        uint256 gRange = vm.lastCallGas().gasTotalUsed;

        uint256[] memory ids = new uint256[](SDK_CHUNK);
        uint256[] memory amts = new uint256[](SDK_CHUNK);
        for (uint256 i; i < SDK_CHUNK; i++) {
            (ids[i], amts[i]) = (2 + SDK_CHUNK + i, 1e6 + i);
        }
        vm.prank(admin);
        redeemer.topUp(drop, address(stock), ids, amts);
        uint256 gList = vm.lastCallGas().gasTotalUsed;

        console2.log("topup_gas fn=range n=400 pass=1 gas=%s cap_pct=%s", gRange, gRange * 100 / TX_GAS_CAP);
        console2.log("topup_gas fn=list n=400 pass=1 gas=%s cap_pct=%s", gList, gList * 100 / TX_GAS_CAP);
        assertLt(gRange, SDK_CEILING, "range chunk under the SDK ceiling");
        assertLt(gList, SDK_CEILING, "list chunk under the SDK ceiling");
        assertEq(redeemer.topUpStockOf(drop, 1 + SDK_CHUNK), 1e6, "range credited");
        assertEq(redeemer.topUpStockOf(drop, 1 + 2 * SDK_CHUNK), 1e6 + SDK_CHUNK - 1, "list credited");
    }

    /// The whole 999 remaining tokens in one call do not fit the 2^24 cap: chunking is required
    /// (the matrix row's "1.000 fits" was wrong, S44: ~555 fit). The failed call changes nothing.
    // @matrix K-04 I-41
    function test_K04_range999_doesNotFitCap_noStateChange() public {
        uint256 bal = stock.balanceOf(admin);
        vm.prank(admin);
        (bool ok,) = address(redeemer).call{gas: TX_GAS_CAP}(
            abi.encodeCall(redeemer.topUpRange, (drop, address(stock), 2, 1000, 1e6))
        );
        assertFalse(ok, "999 in one call fit the cap: revisit TOPUP_CHUNK");
        assertEq(redeemer.topUpStockOf(drop, 2), 0);
        assertEq(stock.balanceOf(admin), bal);
    }
}
