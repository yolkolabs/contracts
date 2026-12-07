// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseFork} from "../utils/BaseFork.sol";
import {Test, console2} from "forge-std/Test.sol";
import {DeployV1} from "../../script/DeployV1.s.sol";
import {Deploy721Stack} from "../../script/Deploy721Stack.s.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DropController} from "../../src/DropController.sol";
import {MockB20} from "../utils/MockB20.sol";

/// D91 lean 721 on a Base fork, deployed by the production path (`DeployV1.deployV1`, Base
/// swap constants from `chainSwap`): every drop is a 45-byte EIP-1167 clone of the stack's
/// YolkoDrop impl, and its ERC-2981 receiver is the Redeemer's per-NFT CREATE2 payee
/// (Pre-Mortem 1). The unit suites (`YolkoDrop.t`, `YolkoDropStack.t`) pin the same rules on
/// mocks; this one pins them on Base state and logs the first full `createDrop` gas (plan Faz 7.4).
/// The stock is a MockB20 etched over NVDAc (F25: forge cannot run the B20 precompile);
/// the real NVDA feed backs the allowlist entry.
/// Run: BASE_FORK=true BASE_RPC_URL=<archive RPC> forge test --match-path 'test/fork/YolkoDrop*' -vv
/// Log line: `lean721_gas op=<createDrop|royaltyInfo> gas=<n>` (in-test, n = 1; add --isolate for per-tx).
contract YolkoDropForkTest is Test {
    address constant NVDAC = 0xb20000000000000000000078ee7ce2fE4908108C;
    address constant NVDA_FEED = 0x04689a41629776563E6822F76f2e57D148d28513;
    uint16 constant BPS = 500;

    DeployV1 st;
    DeployV1.V1 v;
    DropController controller;
    Redeemer redeemer;
    address treasury = makeAddr("treasury-safe");
    address creator = makeAddr("creator");
    bool fork;

    function setUp() public {
        fork = vm.envOr("BASE_FORK", false);
        if (!fork) return;
        BaseFork.select();
        st = new DeployV1();
        v = st.deployV1(address(st), treasury, 100);
        st.verifyV1(v, address(st), treasury, 100);
        controller = DropController(v.stack.controller);
        redeemer = Redeemer(payable(v.stack.redeemer));
        vm.etch(NVDAC, address(new MockB20()).code);
        _allow(address(st), v.registry);
    }

    modifier onFork() {
        if (!fork) {
            vm.skip(true);
            return;
        }
        _;
    }

    function test_fork_dropIsCloneOfImpl() public onFork {
        address drop = _drop(BPS);
        assertEq(drop.code.length, 45, "EIP-1167 runtime");
        assertEq(address(bytes20(_slice(drop.code, 10, 20))), controller.impl(), "clone delegates to the stack impl");
        assertEq(controller.impl(), v.stack.impl);
        st.verifyDrop(v.stack, drop);
        assertEq(YolkoDrop(drop).owner(), creator, "display owner = creator");
        assertEq(YolkoDrop(drop).maxSupply(), 100);
    }

    /// Parity with Redeemer.register: a drop of another stack fails this stack's verifyDrop.
    function test_fork_verifyDrop_rejectsOtherStacksDrop() public onFork {
        DeployV1 st2 = new DeployV1();
        DeployV1.V1 memory v2 = st2.deployV1(address(st2), treasury, 100);
        _allow(address(st2), v2.registry);
        vm.prank(creator);
        address other = DropController(v2.stack.controller).createDrop(_params(BPS));
        st2.verifyDrop(v2.stack, other); // control
        vm.expectRevert(abi.encodeWithSelector(Deploy721Stack.SwapMiswired.selector, "drop.notCloneOfImpl"));
        st.verifyDrop(v.stack, other);
    }

    function test_fork_royaltyInfo_isRedeemerPayee() public onFork {
        address drop = _drop(BPS);
        for (uint256 id = 1; id <= 3; id++) {
            (address rcv, uint256 amt) = YolkoDrop(drop).royaltyInfo(id, 1 ether);
            assertEq(rcv, redeemer.payeeOf(drop, id), "receiver = Redeemer payee of (drop, id)");
            assertEq(amt, 1 ether * uint256(BPS) / 10_000);
            assertEq(rcv.code.length, 0, "payee need not exist (A12)");
        }
        (address a,) = YolkoDrop(drop).royaltyInfo(1, 1 ether);
        (address b,) = YolkoDrop(drop).royaltyInfo(2, 1 ether);
        assertTrue(a != b, "one payee per NFT");
        (address c,) = YolkoDrop(_drop(BPS)).royaltyInfo(1, 1 ether);
        assertTrue(a != c, "one payee per drop");
        YolkoDrop(drop).royaltyInfo(type(uint256).max, 1 ether); // ERC-2981 view never reverts on unknown ids
    }

    function test_fork_royaltyInfo_mintedAndUnmintedAgree() public onFork {
        address drop = _drop(BPS);
        (address before,) = YolkoDrop(drop).royaltyInfo(1, 1 ether);
        vm.prank(v.stack.yolkoMinter); // mint is minter-only; the paid path is Yolko.fork
        assertEq(YolkoDrop(drop).mint(makeAddr("holder"), 1), 1, "ids from 1");
        (address afterMint,) = YolkoDrop(drop).royaltyInfo(1, 1 ether);
        assertEq(before, afterMint, "address is a pure function of (drop, id)");
    }

    function test_fork_royaltyInfo_zeroBps() public onFork {
        address drop = _drop(0);
        (address rcv, uint256 amt) = YolkoDrop(drop).royaltyInfo(7, 1 ether);
        assertEq(rcv, redeemer.payeeOf(drop, 7));
        assertEq(amt, 0);
    }

    function testFuzz_fork_royaltyInfo(uint256 id, uint256 price) public onFork {
        price = bound(price, 0, 1e30);
        address drop = _drop(BPS);
        (address rcv, uint256 amt) = YolkoDrop(drop).royaltyInfo(id, price);
        assertEq(rcv, redeemer.payeeOf(drop, id));
        assertEq(amt, price * BPS / 10_000);
    }

    function test_fork_gas() public onFork {
        DropController.DropParams memory p = _params(BPS);
        vm.prank(creator);
        uint256 g = gasleft();
        address drop = controller.createDrop(p);
        console2.log(string.concat("lean721_gas op=createDrop gas=", vm.toString(g - gasleft())));
        g = gasleft();
        YolkoDrop(drop).royaltyInfo(1, 1 ether);
        console2.log(string.concat("lean721_gas op=royaltyInfo gas=", vm.toString(g - gasleft())));
    }

    // ------------------------------------------------------------- helpers

    /// Registry owner = the deployer (DeployV1.deployV1); on mainnet apply-allowlist.sh does this.
    function _allow(address owner, address registry) internal {
        vm.prank(owner);
        YolkoRegistry(registry).setStock(NVDAC, YolkoRegistry.StockConfig(true, 1, 100, type(uint128).max, NVDA_FEED));
    }

    function _params(uint16 bps) internal pure returns (DropController.DropParams memory) {
        address[] memory stocks = new address[](1); // D99: a single-stock drop
        stocks[0] = NVDAC;
        return DropController.DropParams(
            "t", "T", 100, bps, 75e6, 0, 0, 30 days, "ipfs://base/", "ipfs://contract", 5000, 5000, stocks, false
        );
    }

    function _drop(uint16 bps) internal returns (address drop) {
        vm.prank(creator);
        drop = controller.createDrop(_params(bps));
    }

    function _slice(bytes memory b, uint256 start, uint256 len) internal pure returns (bytes memory out) {
        out = new bytes(len);
        for (uint256 i; i < len; i++) {
            out[i] = b[start + i];
        }
    }
}
