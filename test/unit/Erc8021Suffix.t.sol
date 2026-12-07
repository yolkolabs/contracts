// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";

/// Base Builder Codes (ERC-8021): a client appends `codes ∥ len ∥ schema ∥ 0x8021 x8` to a call's
/// calldata and indexers read it back. The contracts must ignore trailing bytes. This pins that for
/// the user-facing entries (mint, redeem) and for an ERC-20 approve, so a tagged transaction is
/// never the reason a mint reverts. No contract reads msg.data (grep src: none).
contract Erc8021SuffixTest is Backed721Setup {
    // The the Yolko source repository golden value: ox `Attribution.toDataSuffix({ codes: ['bc_b6arksp2'] })`.
    bytes constant SUFFIX = hex"62635f623661726b7370320b0080218021802180218021802180218021";
    address alice = makeAddr("alice");
    address dr;

    function setUp() public {
        _setUpStack();
        dr = _newDrop(creator);
    }

    function test_mintWithUsdc_ignoresTrailingSuffix() public {
        uint256 pay = uint256(minter.saleOf(dr).priceUsdc);
        usdcT.mint(alice, pay);
        vm.deal(alice, REWARD);
        vm.startPrank(alice);
        usdcT.approve(address(minter), pay);
        bytes memory cd = abi.encodeCall(minter.mintWithUsdc, (dr, 1, alice, _legs()));
        (bool ok,) = address(minter).call{value: REWARD}(bytes.concat(cd, SUFFIX));
        vm.stopPrank();
        assertTrue(ok, "tagged mintWithUsdc reverted");
        assertEq(IOwner(dr).ownerOf(1), alice);
    }

    function test_approve_ignoresTrailingSuffix() public {
        vm.prank(alice);
        (bool ok,) = address(usdcT).call(bytes.concat(abi.encodeCall(usdcT.approve, (address(minter), 5)), SUFFIX));
        assertTrue(ok, "tagged approve reverted");
        assertEq(usdcT.allowance(alice, address(minter)), 5);
    }

    function test_redeem_ignoresTrailingSuffix() public {
        uint256 id = _mint(dr, alice, 1);
        vm.startPrank(alice);
        I721(dr).approve(address(redeemer), id);
        (bool ok,) = address(redeemer).call(bytes.concat(abi.encodeCall(redeemer.redeem, (dr, id)), SUFFIX));
        vm.stopPrank();
        assertTrue(ok, "tagged redeem reverted");
    }
}

interface IOwner {
    function ownerOf(uint256) external view returns (address);
}
