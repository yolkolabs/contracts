// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TreasuryCheck} from "./TreasuryCheck.sol";

/// Deploys the Zora 1155 L0 set from the D9 artifacts in `l0/out/` (compiled
/// from Zora's own Sourcify standard-JSON inputs, never from our checkout).
/// Only constructor/initializer arguments are ours.
///
/// Order is forced by immutables: ProtocolRewards and UpgradeGate are baked
/// into the impl; the impl and the three minters are baked into the factory
/// impl. A wrong address here is permanent (design notes), so `run()` re-reads every
/// wired address after deploying and reverts on any mismatch.
///
///   DEPLOYER_ADDRESS, TREASURY_SAFE, TREASURY_OWNER, TREASURY_THRESHOLD must be set
///   (CR-26: TREASURY_SAFE becomes the impl's immutable zoraRewardRecipient, so it is checked
///   to be our Safe before anything is broadcast, as in DeployV1).
///   forge script script/DeployL0_1155.s.sol --rpc-url <url> --broadcast
contract DeployL0_1155 is Script {
    struct L0 {
        address protocolRewards;
        address upgradeGate;
        address fixedPrice;
        address merkle;
        address redeemFactory;
        address attributionLib;
        address impl;
        address factoryImpl;
        address factory;
        address premintImpl;
        address preminter;
    }

    error CreateFailed(string name);
    error Miswired(string what, address want, address got);

    function run() external returns (L0 memory d) {
        d = runWith(vm.envAddress("DEPLOYER_ADDRESS"), vm.envAddress("TREASURY_SAFE"), vm.envAddress("TREASURY_OWNER"), vm.envUint("TREASURY_THRESHOLD"));
    }

    /// run() without the env reads (tests: vm.setEnv is process-wide, parallel tests race on it).
    function runWith(address owner, address treasury, address treasuryOwner, uint256 treasuryThreshold) public returns (L0 memory d) {
        TreasuryCheck.check(treasury, owner, treasuryOwner, treasuryThreshold); // CR-18, FR-6, CR-26
        vm.startBroadcast(owner);
        d = deploy(owner, treasury);
        vm.stopBroadcast();
        verify(d, owner, treasury);
        log(d);
    }

    /// Deploys and wires the set. Callers outside a broadcast (tests) get the
    /// same code path.
    function deploy(address owner, address mintFeeRecipient) public returns (L0 memory d) {
        d.protocolRewards = _create("ProtocolRewards", "");
        d.upgradeGate = _create("UpgradeGate", "");
        // initialize() on UpgradeGate is an unguarded external initializer and
        // runs in a separate transaction from the create. verify() checks the
        // owner before anything that bakes this address in is trusted; on
        // mainnet the runbook checks it before the impl is deployed.
        IUpgradeGate(d.upgradeGate).initialize(owner);
        d.fixedPrice = _create("FixedPriceSaleStrategy", "");
        d.merkle = _create("MerkleMintSaleStrategy", "");
        d.redeemFactory = _create("RedeemMinterFactory", "");
        d.attributionLib = _create("DelegatedTokenCreation", "");
        d.impl = _createLinked(
            "Zora1155Impl",
            // timedSaleStrategy = 0: no ERC20Z/Timed Sale (design notes).
            abi.encode(mintFeeRecipient, d.upgradeGate, d.protocolRewards, address(0)),
            d.attributionLib
        );
        d.factoryImpl = _create("Zora1155FactoryImpl", abi.encode(d.impl, d.merkle, d.fixedPrice, d.redeemFactory));
        d.factory = _create(
            "Zora1155FactoryProxy", abi.encode(d.factoryImpl, abi.encodeCall(IFactory.initialize, (owner)))
        );
        // D10: premint is the only 1155 create path. initialize runs inside
        // the proxy constructor, so it is atomic (unlike UpgradeGate).
        d.premintImpl = _create("PremintExecutorImpl", abi.encode(d.factory));
        d.preminter = _create(
            "PremintExecutorProxy", abi.encode(d.premintImpl, abi.encodeCall(IPreminter.initialize, (owner)))
        );
    }

    function verify(L0 memory d, address owner, address mintFeeRecipient) public view {
        _eq("upgradeGate.owner", owner, IOwnable(d.upgradeGate).owner());
        _eq("factory.owner", owner, IOwnable(d.factory).owner());
        _eq("factory.implementation", d.factoryImpl, IFactory(d.factory).implementation());
        _eq("factory.zora1155Impl", d.impl, IFactory(d.factory).zora1155Impl());
        _eq("factory.fixedPriceMinter", d.fixedPrice, IFactory(d.factory).fixedPriceMinter());
        _eq("factory.merkleMinter", d.merkle, IFactory(d.factory).merkleMinter());
        _eq("factory.redeemMinterFactory", d.redeemFactory, IFactory(d.factory).redeemMinterFactory());
        // Impl immutables have no public getters; read them where the
        // compiler placed them (immutableReferences from the D9 artifact).
        _eq("impl.upgradeGate", d.upgradeGate, _immutableAddress(d.impl, "Zora1155Impl", ".immutableReferences.10485"));
        _eq("impl.timedSaleStrategy", address(0), _immutableAddress(d.impl, "Zora1155Impl", ".immutableReferences.10488"));
        _eq("impl.zoraRewardRecipient", mintFeeRecipient, _immutableAddress(d.impl, "Zora1155Impl", ".immutableReferences.5512"));
        _eq("preminter.owner", owner, IOwnable(d.preminter).owner());
        _eq("preminter.implementation", d.premintImpl, IPreminter(d.preminter).implementation());
        _eq("preminter.zora1155Factory", d.factory, IPreminter(d.preminter).zora1155Factory());
        _eq("impl.protocolRewards", d.protocolRewards, _immutableAddress(d.impl, "Zora1155Impl", ".immutableReferences.5515"));
    }

    function log(L0 memory d) public pure {
        console2.log("ProtocolRewards       ", d.protocolRewards);
        console2.log("UpgradeGate           ", d.upgradeGate);
        console2.log("FixedPriceSaleStrategy", d.fixedPrice);
        console2.log("MerkleMintSaleStrategy", d.merkle);
        console2.log("RedeemMinterFactory   ", d.redeemFactory);
        console2.log("DelegatedTokenCreation", d.attributionLib);
        console2.log("Zora1155Impl          ", d.impl);
        console2.log("Zora1155FactoryImpl   ", d.factoryImpl);
        console2.log("Zora1155Factory proxy ", d.factory);
        console2.log("PremintExecutorImpl   ", d.premintImpl);
        console2.log("PremintExecutor proxy ", d.preminter);
    }

    // ---------------------------------------------------------------- helpers

    function _artifact(string memory name) internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), "/l0/out/", name, ".json"));
    }

    function _create(string memory name, bytes memory args) internal returns (address a) {
        bytes memory code = abi.encodePacked(vm.parseJsonBytes(_artifact(name), ".creationCode"), args);
        assembly {
            a := create(0, add(code, 0x20), mload(code))
        }
        if (a == address(0)) revert CreateFailed(name);
    }

    function _createLinked(string memory name, bytes memory args, address lib) internal returns (address a) {
        string memory json = _artifact(name);
        bytes memory code = vm.parseJsonBytes(json, ".creationCode");
        uint256[] memory offsets = vm.parseJsonUintArray(json, ".creationLinkOffsets");
        bytes20 l = bytes20(lib);
        for (uint256 k; k < offsets.length; k++) {
            for (uint256 i; i < 20; i++) {
                code[offsets[k] + i] = l[i];
            }
        }
        code = abi.encodePacked(code, args);
        assembly {
            a := create(0, add(code, 0x20), mload(code))
        }
        if (a == address(0)) revert CreateFailed(name);
    }

    function _immutableAddress(address target, string memory name, string memory key) internal view returns (address) {
        uint256 start = vm.parseJsonUint(_artifact(name), string.concat(key, "[0].start"));
        bytes memory code = target.code;
        bytes32 word;
        assembly {
            word := mload(add(add(code, 0x20), start))
        }
        return address(uint160(uint256(word)));
    }

    function _eq(string memory what, address want, address got) internal pure {
        if (want != got) revert Miswired(what, want, got);
    }
}

interface IUpgradeGate {
    function initialize(address owner) external;
}

interface IPreminter {
    function initialize(address owner) external;
    function implementation() external view returns (address);
    function zora1155Factory() external view returns (address);
}

interface IOwnable {
    function owner() external view returns (address);
}

interface IFactory {
    function initialize(address owner) external;
    function implementation() external view returns (address);
    function zora1155Impl() external view returns (address);
    function fixedPriceMinter() external view returns (address);
    function merkleMinter() external view returns (address);
    function redeemMinterFactory() external view returns (address);
}
