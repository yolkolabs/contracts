// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Deploy721Stack} from "../../script/Deploy721Stack.s.sol";
import {DropController} from "../../src/DropController.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";

/// D91 lean 721, stack layer (lean-721 plan, Faz 1): the parts of T3, T4, T6, T8 that need
/// the real DropController / Redeemer / YolkoMinter, plus T9 (three redeem paths end to end)
/// and T10 (Redeemer.register and Deploy721Stack.verifyDrop reject the same miswired drop).
/// The impl-only parts are test/unit/YolkoDrop.t.sol.
contract YolkoDropStackTest is Backed721Setup {
    address holder = makeAddr("holder");
    address other = makeAddr("other");

    function setUp() public {
        _setUpStack();
    }

    // ------------------------------------------------------------------ T3 (stack part)

    /// Pre-Mortem 1: the marketplace pays exactly the payee the Redeemer harvests from.
    function test_royaltyInfo_matchesRedeemerPayeeOf() public {
        _mint(drop, holder, 3);
        uint256[4] memory ids = [uint256(1), 2, 3, SUPPLY]; // SUPPLY: not minted yet
        for (uint256 i; i < ids.length; i++) {
            (address r, uint256 amt) = I721(drop).royaltyInfo(ids[i], 2 ether);
            assertEq(r, redeemer.payeeOf(drop, ids[i]), "receiver == Redeemer.payeeOf");
            assertEq(amt, 2 ether * uint256(ROYALTY_BPS) / 10_000);
        }
    }

    // ------------------------------------------------------------------ T4 (stack part)

    /// createDrop clones the impl and initializes the clone in the same transaction, so no
    /// one can initialize a drop before (or after) the controller does.
    function test_create_clonesAndInitializesInOneTx() public {
        address impl = controller.impl();
        assertEq(keccak256(drop.code), keccak256(deployer.cloneRuntime(impl)), "45-byte EIP-1167 clone of impl");
        assertEq(drop.code.length, 45);
        vm.prank(address(controller));
        vm.expectRevert(YolkoDrop.AlreadyInitialized.selector);
        YolkoDrop(drop).initialize("x", "X", "ipfs://x/", "ipfs://x", 1, 0, other, 0);
        vm.prank(address(controller));
        vm.expectRevert(YolkoDrop.AlreadyInitialized.selector);
        YolkoDrop(impl).initialize("x", "X", "ipfs://x/", "ipfs://x", 1, 0, other, 0);
        assertEq(YolkoDrop(drop).owner(), creator);
        assertEq(YolkoDrop(drop).maxSupply(), SUPPLY);
        assertEq(YolkoDrop(drop).royaltyBps(), ROYALTY_BPS);
    }

    // ------------------------------------------------------------------ T6 (stack part)

    /// K4: the sale cannot be rewired after create; the drop itself has no sale surface (T6, impl suite).
    function test_K4_configureOnlyOnce() public {
        YolkoMinter.Sale memory s = minter.saleOf(drop);
        s.priceUsdc = 1;
        s.wallet = other;
        vm.prank(address(controller));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.AlreadyConfigured.selector, drop));
        minter.configure(drop, s);
        assertEq(minter.saleOf(drop).priceUsdc, PRICE_USDC);
        assertEq(minter.saleOf(drop).wallet, redeemer.walletOf(creator));
    }

    // ------------------------------------------------------------------ T8 (stack part)

    function test_owner_controllerSetOwner_onlyCreator() public {
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(DropController.NotCreator.selector, other));
        controller.setOwner(drop, other);

        vm.expectEmit(true, true, true, true, drop);
        emit YolkoDrop.OwnershipTransferred(creator, other);
        vm.prank(creator);
        controller.setOwner(drop, other);
        assertEq(YolkoDrop(drop).owner(), other);

        // The new display owner is not the creator: no control over the drop.
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(DropController.NotCreator.selector, other));
        controller.setOwner(drop, other);
        assertEq(redeemer.creatorOf(drop), creator, "creator unchanged");
    }

    // ------------------------------------------------------------------ T9

    /// Assumption A1: OZ updates ownership before onERC721Received, so the Redeemer owns the
    /// token when it burns it inside the callback.
    function test_redeem_safeTransferBurnsInCallback() public {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        _assertClosedTo(1, holder);
    }

    // @matrix D-14
    function test_redeem_byApproval() public {
        _mint(drop, holder, 1);
        vm.startPrank(holder);
        I721(drop).approve(address(redeemer), 1);
        uint256 paid = redeemer.redeem(drop, 1);
        vm.stopPrank();
        assertEq(paid, MINT_BACKING);
        _assertClosedTo(1, holder);
        vm.prank(other);
        // burned: ownerOf reverts before the owner check
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 1));
        redeemer.redeem(drop, 1);
    }

    /// D27: a plain transferFrom to the Redeemer strands the NFT; anyone burns it, backing to the creator.
    function test_redeem_burnStranded() public {
        _mint(drop, holder, 2);
        uint256 cs = redeemer.creatorStock(drop, address(stock));
        vm.prank(holder);
        I721(drop).transferFrom(holder, address(redeemer), 1);
        vm.prank(other);
        redeemer.burnStranded(drop, 1);
        assertEq(redeemer.creatorStock(drop, address(stock)) - cs, MINT_BACKING, "backing to the creator");
        assertEq(stock.balanceOf(holder), 0);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 1));
        I721(drop).ownerOf(1);
        assertTrue(redeemer.redeemed(drop, 1));
        vm.expectRevert(abi.encodeWithSelector(Redeemer.NotStranded.selector, drop, 2));
        redeemer.burnStranded(drop, 2); // held by the holder, not stranded
    }

    function _assertClosedTo(uint256 id, address to) internal {
        assertEq(stock.balanceOf(to), MINT_BACKING, "holder paid the token's backing");
        assertTrue(redeemer.redeemed(drop, id));
        assertEq(redeemer.mintStockOf(drop, id), 0);
        assertEq(I721(drop).balanceOf(address(redeemer)), 0, "Redeemer keeps no NFT");
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, id));
        I721(drop).ownerOf(id);
    }

    // ------------------------------------------------------------------ T10

    /// A drop whose impl points at another Redeemer, another minter or another payee init
    /// hash is rejected by register (DropMiswired) and by verifyDrop (parity).
    function test_register_rejectsMiswiredDrop() public {
        bytes32 h = redeemer.walletInitCodeHash();
        address[3] memory rd = [makeAddr("other-redeemer"), address(redeemer), address(redeemer)];
        address[3] memory mn = [address(minter), makeAddr("other-minter"), address(minter)];
        bytes32[3] memory hs = [h, h, keccak256("other-payee")];
        for (uint256 i; i < 3; i++) {
            YolkoDrop impl = new YolkoDrop(address(this), mn[i], rd[i], hs[i]);
            address bad = Clones.clone(address(impl));
            YolkoDrop(bad).initialize("b", "B", "ipfs://b/", "ipfs://b", SUPPLY, ROYALTY_BPS, creator, 0);
            vm.prank(address(controller));
            vm.expectRevert(abi.encodeWithSelector(Redeemer.DropMiswired.selector, bad));
            redeemer.register(bad, creator, PRICE_USDC, BACKING_BPS, ROYALTY_BACKING_BPS, R3_BPS, _one(address(stock)));
            vm.expectRevert(abi.encodeWithSelector(Deploy721Stack.SwapMiswired.selector, "drop.notCloneOfImpl"));
            deployer.verifyDrop(stack, bad);
        }
        // The control: the real drop passes both (registered at create, verified in _newDrop).
        deployer.verifyDrop(stack, drop);
    }
}
