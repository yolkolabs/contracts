// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";

/// D91 lean 721, impl layer (lean-721 plan, Faz 1): one EIP-1167 clone of the impl with
/// test addresses as controller, minter and redeemer, so each invariant is pinned without
/// the stack. The stack layer (DropController, Redeemer, YolkoMinter wiring: T4's
/// create-in-one-tx part, T6's configure part, T8's controller part, T9, T10, T3 against
/// the real Redeemer.payeeOf) is test/unit/YolkoDropStack.t.sol.
contract YolkoDropTest is Test {
    address controller = makeAddr("controller");
    address minter = makeAddr("minter");
    address redeemer = makeAddr("redeemer");
    address creator = makeAddr("creator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    bytes32 constant PAYEE_HASH = keccak256("payee-init-code");
    uint16 constant ROYALTY_BPS = 500;
    uint64 constant CAP = 5;
    string constant BASE = "ipfs://bafydir/";
    string constant CURI = "ipfs://bafycontract";

    YolkoDrop impl;

    function setUp() public {
        impl = new YolkoDrop(controller, minter, redeemer, PAYEE_HASH);
    }

    function _clone(uint64 cap) internal returns (YolkoDrop d) {
        d = YolkoDrop(Clones.clone(address(impl)));
        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, CURI, cap, ROYALTY_BPS, creator, 0);
    }

    function _mint(YolkoDrop d, address to, uint256 qty) internal returns (uint256 first) {
        vm.prank(minter);
        first = d.mint(to, qty);
    }

    function _payee(address d, uint256 id) internal view returns (address) {
        bytes32 salt = keccak256(abi.encode(d, id));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), redeemer, salt, PAYEE_HASH)))));
    }

    // ------------------------------------------------------------------ T1

    function test_mint_onlyMinter_idsFromOne_capSoldOut() public {
        YolkoDrop d = _clone(CAP);
        address[3] memory others = [controller, redeemer, creator];
        for (uint256 i; i < others.length; i++) {
            vm.prank(others[i]);
            vm.expectRevert(YolkoDrop.NotMinter.selector);
            d.mint(alice, 1);
        }

        assertEq(_mint(d, alice, 3), 1, "ids start at 1");
        assertEq(d.ownerOf(1), alice);
        assertEq(d.ownerOf(3), alice);
        assertEq(d.totalMinted(), 3);
        assertEq(d.balanceOf(alice), 3);

        vm.prank(minter);
        vm.expectRevert(YolkoDrop.SoldOut.selector);
        d.mint(bob, 3); // 3 + 3 > 5

        assertEq(_mint(d, bob, 2), 4, "next id = totalMinted + 1");
        assertEq(d.ownerOf(5), bob);
        assertEq(d.totalMinted(), CAP);

        vm.prank(minter);
        vm.expectRevert(YolkoDrop.SoldOut.selector);
        d.mint(bob, 1); // exactly at cap

        YolkoDrop d2 = _clone(CAP);
        vm.prank(minter);
        vm.expectRevert(YolkoDrop.ZeroQuantity.selector);
        d2.mint(alice, 0);
        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidReceiver.selector, address(0)));
        d2.mint(address(0), 1);
    }

    // ------------------------------------------------------------------ T2

    /// F31/R-8: the holder can no longer burn (and thereby shift the backing to the creator).
    function test_F31_holderCannotBurn() public {
        YolkoDrop d = _clone(CAP);
        _mint(d, alice, 1);

        vm.prank(alice);
        vm.expectRevert(YolkoDrop.NotRedeemer.selector);
        d.burn(1);

        vm.prank(alice);
        d.setApprovalForAll(bob, true);
        vm.prank(bob);
        vm.expectRevert(YolkoDrop.NotRedeemer.selector);
        d.burn(1);

        address[2] memory others = [controller, minter];
        for (uint256 i; i < others.length; i++) {
            vm.prank(others[i]);
            vm.expectRevert(YolkoDrop.NotRedeemer.selector);
            d.burn(1);
        }
        assertEq(d.ownerOf(1), alice, "still alive");
    }

    function test_burn_onlyRedeemerHeldToken() public {
        YolkoDrop d = _clone(CAP);
        _mint(d, alice, 2);

        // Approval does not count: the Redeemer must hold the token itself.
        vm.prank(alice);
        d.approve(redeemer, 1);
        vm.prank(redeemer);
        vm.expectRevert(abi.encodeWithSelector(YolkoDrop.BurnNotHeld.selector, 1));
        d.burn(1);

        vm.prank(redeemer);
        vm.expectRevert(abi.encodeWithSelector(YolkoDrop.BurnNotHeld.selector, 99));
        d.burn(99); // nonexistent

        vm.prank(alice);
        d.transferFrom(alice, redeemer, 2);
        vm.prank(redeemer);
        d.burn(2);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 2));
        d.ownerOf(2);
        assertEq(d.balanceOf(redeemer), 0);
        assertEq(d.totalMinted(), 2, "burn does not lower totalMinted (ids are never reused)");

        vm.prank(redeemer);
        vm.expectRevert(abi.encodeWithSelector(YolkoDrop.BurnNotHeld.selector, 2));
        d.burn(2); // already burned
    }

    // ------------------------------------------------------------------ T3

    /// The receiver is the same CREATE2 address Redeemer.payeeOf derives (deployer = redeemer,
    /// salt = (drop, id)); it never reverts, also for an unminted id (A12: the payee need not exist).
    function testFuzz_royaltyInfo_matchesPayeeFormula(uint256 id, uint128 price) public {
        YolkoDrop d = _clone(CAP);
        (address r, uint256 amt) = d.royaltyInfo(id, price);
        assertEq(r, _payee(address(d), id), "payee");
        assertEq(amt, uint256(price) * ROYALTY_BPS / 10_000, "amount");
    }

    function test_royaltyInfo_perTokenAndPerDrop() public {
        YolkoDrop d = _clone(CAP);
        YolkoDrop d2 = _clone(CAP);
        (address r1,) = d.royaltyInfo(1, 1 ether);
        (address r2,) = d.royaltyInfo(2, 1 ether);
        (address r1b,) = d2.royaltyInfo(1, 1 ether);
        assertTrue(r1 != r2 && r1 != r1b, "one payee per (drop, id)");
        (, uint256 amt) = d.royaltyInfo(1, 1 ether);
        assertEq(amt, 0.05 ether);
    }

    // ------------------------------------------------------------------ T4

    function test_init_onlyController_once_implLocked() public {
        vm.prank(controller);
        vm.expectRevert(YolkoDrop.AlreadyInitialized.selector);
        impl.initialize("x", "X", BASE, CURI, CAP, ROYALTY_BPS, creator, 0); // the impl itself is locked

        YolkoDrop d = YolkoDrop(Clones.clone(address(impl)));
        address[3] memory others = [minter, redeemer, creator];
        for (uint256 i; i < others.length; i++) {
            vm.prank(others[i]);
            vm.expectRevert(YolkoDrop.NotController.selector);
            d.initialize("x", "X", BASE, CURI, CAP, ROYALTY_BPS, creator, 0);
        }

        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, CURI, CAP, ROYALTY_BPS, creator, 0);
        vm.prank(controller);
        vm.expectRevert(YolkoDrop.AlreadyInitialized.selector);
        d.initialize("x", "X", "ipfs://other/", CURI, 1000, 1000, alice, 0);
        assertEq(d.maxSupply(), CAP);
        assertEq(d.royaltyBps(), ROYALTY_BPS);
        assertEq(d.owner(), creator);

        // The clone reads the impl's immutables.
        assertEq(d.controller(), controller);
        assertEq(d.minter(), minter);
        assertEq(d.redeemer(), redeemer);
        assertEq(d.payeeInitCodeHash(), PAYEE_HASH);
    }

    // ------------------------------------------------------------------ T5

    /// Premise 10: the L0 renderer's tokenURI is base + toString(id) + "".
    function test_tokenURI_parityWithL0Renderer() public {
        YolkoDrop d = _clone(CAP);
        _mint(d, alice, 3);
        assertEq(d.tokenURI(1), string.concat(BASE, "1"));
        assertEq(d.tokenURI(3), string.concat(BASE, "3"));
        assertEq(d.contractURI(), CURI);
        assertEq(d.baseURI(), BASE); // Arena reads the game manifest at base + "game.json"
        assertEq(d.name(), "Drop");
        assertEq(d.symbol(), "DRP");
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 4));
        d.tokenURI(4);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 0));
        d.tokenURI(0);
    }

    /// baseURI reads before any mint (Arena reads a drop's manifest from it, D42: fixed at init).
    function test_baseURI_beforeMint() public {
        YolkoDrop d = _clone(CAP);
        assertEq(d.totalMinted(), 0);
        assertEq(d.baseURI(), BASE);
    }

    // ------------------------------------------------------------------ T6 (drop part)

    /// K4: no sale, funds recipient, renderer, role, upgrade or multicall surface on the drop.
    /// Every call fails, from the controller (the most trusted caller) and from the owner.
    /// The configure-once part (YolkoMinter) is in the stack suite.
    // @matrix C-08 C-25
    function test_K4_noRoutingOrSaleSurface() public {
        YolkoDrop d = _clone(CAP);
        bytes[] memory calls = new bytes[](13);
        calls[0] = abi.encodeWithSignature("purchase(uint256)", 1);
        calls[1] = abi.encodeWithSignature("purchasePresale(uint256,uint256,uint256,bytes32[])", 1, 1, 0, new bytes32[](0));
        calls[2] = abi.encodeWithSignature("mintWithRewards(address,uint256,string,address)", alice, 1, "", address(0));
        calls[3] = abi.encodeWithSignature("adminMint(address,uint256)", alice, 1);
        calls[4] = abi.encodeWithSignature(
            "setSaleConfiguration(uint104,uint32,uint64,uint64,uint64,uint64,bytes32)", 0, 0, 0, type(uint64).max, 0, 0, bytes32(0)
        );
        calls[5] = abi.encodeWithSignature("setFundsRecipient(address)", alice);
        calls[6] = abi.encodeWithSignature("withdraw()");
        calls[7] = abi.encodeWithSignature("setMetadataRenderer(address,bytes)", alice, "");
        calls[8] = abi.encodeWithSignature("finalizeOpenEdition()");
        calls[9] = abi.encodeWithSignature("grantRole(bytes32,address)", bytes32(0), alice);
        calls[10] = abi.encodeWithSignature("upgradeTo(address)", alice);
        calls[11] = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", alice, "");
        calls[12] = abi.encodeWithSignature("multicall(bytes[])", new bytes[](0));
        address[2] memory callers = [controller, creator];
        for (uint256 c; c < callers.length; c++) {
            for (uint256 i; i < calls.length; i++) {
                vm.prank(callers[c]);
                (bool ok, bytes memory ret) = address(d).call(calls[i]);
                assertFalse(ok, string.concat("selector reachable: ", vm.toString(bytes4(calls[i]))));
                // Empty revert data = the dispatcher has no such selector (not an access check).
                assertEq(ret.length, 0, string.concat("selector exists: ", vm.toString(bytes4(calls[i]))));
            }
        }
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool sent, bytes memory r) = address(d).call{value: 1 wei}("");
        assertFalse(sent, "no receive/fallback");
        assertEq(r.length, 0, "no receive/fallback");
        assertEq(address(d).balance, 0);
        assertEq(d.totalMinted(), 0, "nothing minted");
    }

    // ------------------------------------------------------------------ T7

    function test_supportsInterface() public {
        YolkoDrop d = _clone(CAP);
        assertTrue(d.supportsInterface(0x01ffc9a7), "ERC165");
        assertTrue(d.supportsInterface(0x80ac58cd), "ERC721");
        assertTrue(d.supportsInterface(0x5b5e139f), "ERC721Metadata");
        assertTrue(d.supportsInterface(0x2a55205a), "ERC2981");
        assertFalse(d.supportsInterface(0x7965db0b), "no AccessControl");
        assertFalse(d.supportsInterface(0x780e9d63), "no ERC721Enumerable");
        assertFalse(d.supportsInterface(0xffffffff), "ERC165 invalid id");
    }

    // ------------------------------------------------------------------ T8 (drop part)

    function test_owner_display_only() public {
        YolkoDrop d = YolkoDrop(Clones.clone(address(impl)));
        vm.expectEmit(true, true, true, true, address(d));
        emit YolkoDrop.OwnershipTransferred(address(0), creator);
        vm.prank(controller);
        d.initialize("Drop", "DRP", BASE, CURI, CAP, ROYALTY_BPS, creator, 0);
        assertEq(d.owner(), creator);

        address[3] memory others = [creator, minter, alice];
        for (uint256 i; i < others.length; i++) {
            vm.prank(others[i]);
            vm.expectRevert(YolkoDrop.NotController.selector);
            d.setOwner(alice);
        }

        vm.expectEmit(true, true, true, true, address(d));
        emit YolkoDrop.OwnershipTransferred(creator, bob);
        vm.prank(controller);
        d.setOwner(bob);
        assertEq(d.owner(), bob);

        // The display owner gets no right: no mint, no burn, no init.
        vm.startPrank(bob);
        vm.expectRevert(YolkoDrop.NotMinter.selector);
        d.mint(bob, 1);
        vm.expectRevert(YolkoDrop.NotRedeemer.selector);
        d.burn(1);
        vm.expectRevert(YolkoDrop.NotController.selector);
        d.initialize("x", "X", BASE, CURI, CAP, ROYALTY_BPS, bob, 0);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ T11

    /// S42 §3.2 item 2: no SELFDESTRUCT (0xff) or DELEGATECALL (0xf4) opcode in the impl
    /// runtime, so a clone's impl can neither be destroyed nor redirected. PUSH data and the
    /// CBOR metadata trailer are skipped (bytes there are data, not opcodes).
    function test_impl_noSelfdestructNoDelegatecall() public view {
        bytes memory code = address(impl).code;
        uint256 meta = (uint256(uint8(code[code.length - 2])) << 8 | uint8(code[code.length - 1])) + 2;
        uint256 end = code.length - meta;
        uint256 ops;
        for (uint256 i; i < end; i++) {
            uint8 op = uint8(code[i]);
            assertTrue(op != 0xff, string.concat("SELFDESTRUCT at ", vm.toString(i)));
            assertTrue(op != 0xf4, string.concat("DELEGATECALL at ", vm.toString(i)));
            if (op >= 0x60 && op <= 0x7f) i += op - 0x5f; // PUSH1..PUSH32 data
            ops++;
        }
        assertGt(ops, 1000, "scanned the code, not only the trailer");
    }

    // ------------------------------------------------------------------ T12

    function test_sizes() public {
        uint256 implSize = address(impl).code.length;
        uint256 redeemerSize = vm.getDeployedCode("Redeemer.sol:Redeemer").length;
        emit log_named_uint("YolkoDrop impl runtime bytes", implSize);
        emit log_named_uint("Redeemer runtime bytes", redeemerSize);
        assertLt(implSize, 24_576, "EIP-170: impl");
        assertLt(redeemerSize, 24_576, "EIP-170: Redeemer");
        assertEq(Clones.clone(address(impl)).code.length, 45, "EIP-1167 runtime");
    }
}
