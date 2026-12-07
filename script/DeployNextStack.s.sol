// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {Deploy721Stack} from "./Deploy721Stack.s.sol";
import {TreasuryCheck} from "./TreasuryCheck.sol";
import {DropController} from "../src/DropController.sol";
import {Redeemer} from "../src/Redeemer.sol";
import {StockConverter} from "../src/StockConverter.sol";
import {YolkoMinter} from "../src/YolkoMinter.sol";

/// Stack identity plan Faz B1: the next 721 stack (v2, v3, ...) next to a live one. The
/// contracts are immutable, so a fix ships as four new contracts (Redeemer, YolkoDrop impl,
/// YolkoMinter, DropController) and the old stack keeps working. The new stack shares the
/// previous one's core (S6): Registry, ProtocolRewards, Treasury Safe and feeSink. Every
/// core address given in env is compared with what the previous stack is wired to ON CHAIN
/// before anything is sent (Miswired "core.*"), and again after the deploy.
///
/// No contract code changes here; this is deployStack + verifyStack with the core check.
///
/// Env: DEPLOYER_ADDRESS, PREV_DROP_CONTROLLER (the current last stack), TREASURY_SAFE,
/// TREASURY_OWNER, TREASURY_THRESHOLD, PROTOCOL_REWARDS, STOCK_REGISTRY, ETH_MAX_SLIPPAGE_BPS
/// (+ Sepolia swap addresses, see chainSwap). verifyNextStack also: NEXT_START_NONCE.
/// Simulate: forge script script/DeployNextStack.s.sol --sig 'runNextStack()' --rpc-url base
/// Runbook: (internal doc)
contract DeployNextStack is Deploy721Stack {
    struct Core {
        address registry;
        address protocolRewards;
        address treasury;
        address feeSink;
    }

    function runNextStack() external returns (Stack memory s) {
        address deployer = vm.envAddress("DEPLOYER_ADDRESS");
        address prev = vm.envAddress("PREV_DROP_CONTROLLER");
        Params memory p = _paramsFromEnv();
        TreasuryCheck.check(p.treasury, deployer, vm.envAddress("TREASURY_OWNER"), vm.envUint("TREASURY_THRESHOLD")); // CR-18, FR-6
        checkCore(prev, p);

        vm.startBroadcast(deployer);
        s = deployStack(p, deployer);
        vm.stopBroadcast();

        verifyNext(prev, s, p);
        logNext(prev, s, p);
    }

    /// FR-7: the second read, from chain, without --broadcast after the deploy.
    function verifyNextStack() external view returns (Stack memory s) {
        address deployer = vm.envAddress("DEPLOYER_ADDRESS");
        address prev = vm.envAddress("PREV_DROP_CONTROLLER");
        Params memory p = _paramsFromEnv();
        TreasuryCheck.check(p.treasury, deployer, vm.envAddress("TREASURY_OWNER"), vm.envUint("TREASURY_THRESHOLD"));
        s = deployedStack(deployer, vm.envUint("NEXT_START_NONCE"));
        verifyNext(prev, s, p);
        logNext(prev, s, p);
        console2.log("verify ok (from chain)");
    }

    /// The core the previous stack is wired to, read from chain.
    function coreOf(address prevController) public view returns (Core memory c) {
        if (prevController.code.length == 0) revert Miswired("prev.controller(no code)", prevController, address(0));
        DropController pc = DropController(prevController);
        Redeemer r = Redeemer(payable(pc.redeemer()));
        YolkoMinter m = YolkoMinter(pc.yolkoMinter());
        c.registry = r.registry();
        c.feeSink = r.feeSink();
        c.protocolRewards = m.protocolRewards();
        c.treasury = m.treasury();
    }

    /// v1 wiring (DeployV1._params): feeSink = Treasury Safe.
    function nextParams(address treasury, address protocolRewards, address registry, uint16 ethSlip)
        public
        view
        returns (Params memory p)
    {
        p = Params(treasury, protocolRewards, treasury, chainSwap(registry, ethSlip));
    }

    /// S6: the given core is the previous stack's. `want` is the chain, `got` the env.
    function checkCore(address prevController, Params memory p) public view {
        Core memory c = coreOf(prevController);
        _eq("core.registry", c.registry, p.swap.registry);
        _eq("core.protocolRewards", c.protocolRewards, p.protocolRewards);
        _eq("core.treasury", c.treasury, p.treasury);
        _eq("core.feeSink", c.feeSink, p.feeSink);
    }

    /// checkCore, then deployStack (the test entry; runNextStack broadcasts in between).
    function deployNext(address prevController, Params memory p, address deployer) public returns (Stack memory s) {
        checkCore(prevController, p);
        s = deployStack(p, deployer);
    }

    function verifyNext(address prevController, Stack memory s, Params memory p) public view {
        if (s.controller == prevController) revert Miswired("next.controller(same as prev)", address(0), s.controller);
        verifyStack(s, p);
        checkCore(prevController, p);
    }

    /// Addresses deployStack creates from `start`, in its order. Reverts on a gap or no code.
    function deployedStack(address deployer, uint256 start) public view returns (Stack memory s) {
        if (vm.getNonce(deployer) < start + STACK_CREATES) {
            revert NonceDrift(start + STACK_CREATES, vm.getNonce(deployer));
        }
        s.redeemer = _created(deployer, start, "redeemer");
        s.impl = _created(deployer, start + 1, "impl");
        s.yolkoMinter = _created(deployer, start + 2, "yolkoMinter");
        s.controller = _created(deployer, start + 3, "controller");
    }

    function logNext(address prevController, Stack memory s, Params memory p) public view {
        Core memory c = coreOf(prevController);
        console2.log("prev controller        ", prevController);
        address prevConverter = Redeemer(payable(DropController(prevController).redeemer())).converter(); // P24
        console2.log("prev ethMaxSlippageBps ", StockConverter(prevConverter).ethMaxSlippageBps());
        console2.log("shared registry        ", c.registry);
        console2.log("shared protocolRewards ", c.protocolRewards);
        logStack(s, p);
        console2.log("NEXT: add { id, dropController, startBlock } LAST in the Yolko source repository (runbook stack-migration)");
    }

    function _paramsFromEnv() internal view returns (Params memory) {
        return nextParams(
            vm.envAddress("TREASURY_SAFE"),
            vm.envAddress("PROTOCOL_REWARDS"),
            vm.envAddress("STOCK_REGISTRY"),
            ethSlippageFromEnv()
        );
    }

    function _created(address deployer, uint256 nonce, string memory what) internal view returns (address a) {
        a = vm.computeCreateAddress(deployer, nonce);
        if (a.code.length == 0) revert Miswired(string.concat(what, "(no code)"), a, address(0));
    }
}
