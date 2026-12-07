// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseFork} from "../utils/BaseFork.sol";
import {Test} from "forge-std/Test.sol";
import {DeployV1} from "../../script/DeployV1.s.sol";
import {Deploy721Stack} from "../../script/Deploy721Stack.s.sol";
import {DeployNextStack} from "../../script/DeployNextStack.s.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";

/// Stack identity plan Faz B1 (S6): a v2 stack opens on v1's core. The Registry, ProtocolRewards,
/// Treasury and feeSink it is given must be the ones the previous stack is wired to (read from
/// chain), or the deploy reverts Miswired before anything is sent.
contract DeployNextStackForkTest is Test {
    DeployV1 v1s;
    DeployNextStack nx;
    DeployV1.V1 v1;
    address treasury;
    bool fork;

    function setUp() public {
        fork = vm.envOr("BASE_FORK", false);
        if (!fork) return;
        BaseFork.select();
        v1s = new DeployV1();
        nx = new DeployNextStack();
        treasury = makeAddr("treasury-safe");
        v1 = v1s.deployV1(address(v1s), treasury, 100);
    }

    modifier onFork() {
        if (!fork) {
            vm.skip(true);
            return;
        }
        _;
    }

    function test_fork_coreOfReadsThePreviousStack() public onFork {
        DeployNextStack.Core memory c = nx.coreOf(v1.stack.controller);
        assertEq(c.registry, v1.registry);
        assertEq(c.protocolRewards, v1.protocolRewards);
        assertEq(c.treasury, treasury);
        assertEq(c.feeSink, treasury);
    }

    function test_fork_nextStackSharesTheCore() public onFork {
        Deploy721Stack.Params memory p = nx.nextParams(treasury, v1.protocolRewards, v1.registry, 150);
        nx.checkCore(v1.stack.controller, p);
        uint256 start = vm.getNonce(address(nx));
        Deploy721Stack.Stack memory s = nx.deployNext(v1.stack.controller, p, address(nx));
        nx.verifyStack(s, p);
        assertTrue(s.controller != v1.stack.controller);
        assertTrue(s.redeemer != v1.stack.redeemer);
        assertEq(Redeemer(payable(s.redeemer)).registry(), v1.registry);
        assertEq(YolkoMinter(s.yolkoMinter).protocolRewards(), v1.protocolRewards);
        assertEq(YolkoMinter(s.yolkoMinter).treasury(), treasury);
        // a fix may change the band (P24: held by the converter the Redeemer built)
        assertEq(StockConverter(Redeemer(payable(s.redeemer)).converter()).ethMaxSlippageBps(), 150);
        // The second read (FR-7 pattern): addresses rebuilt from the start nonce.
        Deploy721Stack.Stack memory again = nx.deployedStack(address(nx), start);
        assertEq(again.redeemer, s.redeemer);
        assertEq(again.impl, s.impl);
        assertEq(again.yolkoMinter, s.yolkoMinter);
        assertEq(again.controller, s.controller);
    }

    function test_fork_wrongRegistryIsMiswired() public onFork {
        Deploy721Stack.Params memory p = nx.nextParams(treasury, v1.protocolRewards, makeAddr("other-registry"), 100);
        vm.expectRevert(
            abi.encodeWithSelector(Deploy721Stack.Miswired.selector, "core.registry", v1.registry, makeAddr("other-registry"))
        );
        nx.checkCore(v1.stack.controller, p);
    }

    function test_fork_wrongProtocolRewardsIsMiswired() public onFork {
        Deploy721Stack.Params memory p = nx.nextParams(treasury, makeAddr("other-pr"), v1.registry, 100);
        vm.expectRevert(
            abi.encodeWithSelector(Deploy721Stack.Miswired.selector, "core.protocolRewards", v1.protocolRewards, makeAddr("other-pr"))
        );
        nx.checkCore(v1.stack.controller, p);
    }

    function test_fork_wrongTreasuryIsMiswired() public onFork {
        Deploy721Stack.Params memory p = nx.nextParams(makeAddr("other-safe"), v1.protocolRewards, v1.registry, 100);
        vm.expectRevert(abi.encodeWithSelector(Deploy721Stack.Miswired.selector, "core.treasury", treasury, makeAddr("other-safe")));
        nx.checkCore(v1.stack.controller, p);
    }

    function test_fork_deployNextRefusesAWrongCoreBeforeCreating() public onFork {
        Deploy721Stack.Params memory p = nx.nextParams(treasury, makeAddr("other-pr"), v1.registry, 100);
        uint256 n = vm.getNonce(address(nx));
        vm.expectRevert();
        nx.deployNext(v1.stack.controller, p, address(nx));
        assertEq(vm.getNonce(address(nx)), n);
    }
}
