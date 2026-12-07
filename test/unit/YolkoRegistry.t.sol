// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";

contract Token is ERC20 {
    uint8 immutable dec;

    constructor(uint8 d) ERC20("t", "t") {
        dec = d;
    }

    function decimals() public view override returns (uint8) {
        return dec;
    }
}

/// ERC-1271 wallet whose single EOA owner signs (smart-account creator, P5).
contract Wallet1271 is IERC1271 {
    address immutable signer;

    constructor(address s) {
        signer = s;
    }

    function isValidSignature(bytes32 h, bytes calldata sig) external view returns (bytes4) {
        return ECDSA.recover(h, sig) == signer ? IERC1271.isValidSignature.selector : bytes4(0);
    }
}

contract YolkoRegistryTest is Test {
    YolkoRegistry reg;
    address owner = makeAddr("owner");
    address minter = makeAddr("minter");
    address collection = makeAddr("collection");
    address admin;
    uint256 adminPk;
    address stock;
    address feed = makeAddr("feed");

    function setUp() public {
        (admin, adminPk) = makeAddrAndKey("creator");
        reg = new YolkoRegistry(owner);
        vm.startPrank(owner);
        reg.setMinter(minter);
        stock = address(new Token(8));
        reg.setStock(stock, _cfg(true));
        vm.stopPrank();
    }

    function _cfg(bool allowed) internal view returns (YolkoRegistry.StockConfig memory) {
        return YolkoRegistry.StockConfig({
            allowed: allowed,
            tier: 1,
            maxSlippageBps: 100,
            maxClaimUSDC: 10_000e6,
            feed: feed
        });
    }

    function _sig(uint256 pk, address c, address s) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(pk, reg.stockSelectionDigest(c, s));
        return abi.encodePacked(r, ss, v);
    }

    function test_register_storesStockOnce() public {
        bytes memory sig = _sig(adminPk, collection, stock);
        vm.prank(minter);
        reg.registerWithSig(collection, admin, stock, sig);
        assertEq(reg.stockOf(collection), stock);
        assertTrue(reg.isRegistered(collection));

        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(YolkoRegistry.AlreadyRegistered.selector, collection));
        reg.registerWithSig(collection, admin, stock, sig);
    }

    function test_register_onlyMinter() public {
        bytes memory sig = _sig(adminPk, collection, stock);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(YolkoRegistry.NotMinter.selector, admin));
        reg.registerWithSig(collection, admin, stock, sig);
    }

    function test_register_unknownStockReverts() public {
        address other = address(new Token(8));
        bytes memory sig = _sig(adminPk, collection, other);
        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(YolkoRegistry.StockNotAllowed.selector, other));
        reg.registerWithSig(collection, admin, other, sig);
    }

    function test_register_disallowedStockReverts() public {
        vm.prank(owner);
        reg.setStock(stock, _cfg(false));
        bytes memory sig = _sig(adminPk, collection, stock);
        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(YolkoRegistry.StockNotAllowed.selector, stock));
        reg.registerWithSig(collection, admin, stock, sig);
    }

    function test_register_signatureFromNonAdminReverts() public {
        (, uint256 otherPk) = makeAddrAndKey("not-admin");
        bytes memory sig = _sig(otherPk, collection, stock);
        vm.prank(minter);
        vm.expectRevert(YolkoRegistry.BadSignature.selector);
        reg.registerWithSig(collection, admin, stock, sig);
    }

    function test_register_signatureForOtherCollectionReverts() public {
        bytes memory sig = _sig(adminPk, makeAddr("other-collection"), stock);
        vm.prank(minter);
        vm.expectRevert(YolkoRegistry.BadSignature.selector);
        reg.registerWithSig(collection, admin, stock, sig);
    }

    function test_register_erc1271AdminAccepted() public {
        address wallet = address(new Wallet1271(admin));
        bytes memory sig = _sig(adminPk, collection, stock);
        vm.prank(minter);
        reg.registerWithSig(collection, wallet, stock, sig);
        assertEq(reg.stockOf(collection), stock);
    }

    // @matrix D-32
    function test_setStock_onlyOwner() public {
        (bool allowed0,,,,) = reg.allowedStocks(stock);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", admin));
        reg.setStock(stock, _cfg(!allowed0));
        (bool allowed,,,,) = reg.allowedStocks(stock);
        assertEq(allowed, allowed0, "listing unchanged");
    }

    function test_setStock_rejectsNon8Decimals() public {
        address six = address(new Token(6));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(YolkoRegistry.BadDecimals.selector, six, 6));
        reg.setStock(six, _cfg(true));
    }

    function test_setStock_allowedNeedsFeed() public {
        YolkoRegistry.StockConfig memory c = _cfg(true);
        c.feed = address(0);
        vm.prank(owner);
        vm.expectRevert(YolkoRegistry.BadConfig.selector);
        reg.setStock(stock, c);
    }

    function test_setStock_slippageCap() public {
        YolkoRegistry.StockConfig memory c = _cfg(true);
        c.maxSlippageBps = 10_001;
        vm.prank(owner);
        vm.expectRevert(YolkoRegistry.BadConfig.selector);
        reg.setStock(stock, c);
    }

    function test_disallowAfterRegister_keepsRecord() public {
        bytes memory sig = _sig(adminPk, collection, stock);
        vm.prank(minter);
        reg.registerWithSig(collection, admin, stock, sig);
        vm.prank(owner);
        reg.setStock(stock, _cfg(false));
        assertEq(reg.stockOf(collection), stock, "stock never rewritten; claim falls back to USDC");
        (bool allowed,,,,) = reg.allowedStocks(stock);
        assertFalse(allowed);
    }

    // @matrix A-64 D-32
    /// F1.5 (a), user decision 2026-12-01: renouncing would lose the brake (feed = 0) and
    /// the allowlist for good, so it reverts for everyone; the two-step transfer still works.
    function test_renounceOwnership_keepsOwner() public {
        vm.prank(owner);
        vm.expectRevert(YolkoRegistry.RenounceDisabled.selector);
        reg.renounceOwnership();
        vm.expectRevert(YolkoRegistry.RenounceDisabled.selector);
        reg.renounceOwnership();
        assertEq(reg.owner(), owner, "owner kept");
        address next = makeAddr("next");
        vm.prank(owner);
        reg.transferOwnership(next);
        assertEq(reg.owner(), owner, "pending until accepted");
        assertEq(reg.pendingOwner(), next);
        vm.prank(next);
        reg.acceptOwnership();
        assertEq(reg.owner(), next);
        assertEq(reg.pendingOwner(), address(0));
    }
}
