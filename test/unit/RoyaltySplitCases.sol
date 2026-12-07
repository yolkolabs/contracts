// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Shared royalty split case table (plan T4 parity, D35/D36). Every royalty asset
/// (ETH, WETH, USDC) is run through this one list; expected values are computed by
/// hand from design notes (fee = f*r3; g = f*rb; backing = g - g*r3; creator = rest).
library RoyaltySplitCases {
    struct Case {
        uint256 fresh;
        uint16 royaltyBackingBps;
        uint16 r3Bps;
        bool live; // false = NFT already redeemed: no backing, all to creator less R3
        uint256 backing;
        uint256 creator;
        uint256 fee;
    }

    function all() internal pure returns (Case[] memory cs) {
        cs = new Case[](13);
        cs[0] = Case(1e18, 5000, 100, true, 495e15, 495e15, 1e16);
        cs[1] = Case(1e18, 5000, 100, false, 0, 990e15, 1e16);
        cs[2] = Case(12_345_679, 3333, 300, true, 3_991_370, 7_983_939, 370_370);
        cs[3] = Case(12_345_679, 3333, 300, false, 0, 11_975_309, 370_370);
        cs[4] = Case(1, 5000, 100, true, 0, 1, 0);
        cs[5] = Case(1e6, 10_000, 0, true, 1e6, 0, 0);
        cs[6] = Case(1e6, 0, 300, true, 0, 970_000, 30_000);
        cs[7] = Case(99, 5000, 300, true, 48, 49, 2);
        cs[8] = Case(1e6, 10_000, 300, true, 970_000, 0, 30_000);
        // D78: royalty R3 10% (1000 bps), the deployed rate.
        cs[9] = Case(1e18, 5000, 1000, true, 45e16, 45e16, 1e17);
        cs[10] = Case(1e18, 5000, 1000, false, 0, 9e17, 1e17);
        cs[11] = Case(12_345_679, 5000, 1000, true, 5_555_556, 5_555_556, 1_234_567);
        cs[12] = Case(99, 5000, 1000, true, 45, 45, 9);
    }
}
