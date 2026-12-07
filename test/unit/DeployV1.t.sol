// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployV1} from "../../script/DeployV1.s.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {DropController} from "../../src/DropController.sol";
import {Deploy721Stack} from "../../script/Deploy721Stack.s.sol";
import {MockCLFactory} from "../utils/MockCL.sol";

/// v1 deploy script (D34) without a fork: Base Sepolia chain id with dummy swap
/// addresses (the Redeemer only stores them), plus the allowlist config parser. P29: the
/// minter and converter read `poolImplementation()` of each CL factory at construction, so
/// the two dummy factories carry mock factory code (a codeless factory reverts the deploy).
contract DeployV1Test is Test {
    DeployV1 st;
    address treasury = makeAddr("treasury-safe");

    function setUp() public {
        st = new DeployV1();
    }

    function _sepoliaEnv() internal {
        vm.setEnv("BASE_SEPOLIA_WETH", vm.toString(makeAddr("weth")));
        vm.setEnv("BASE_SEPOLIA_USDC", vm.toString(makeAddr("usdc")));
        vm.setEnv("BASE_SEPOLIA_ETH_USD_FEED", vm.toString(makeAddr("eth-usd")));
        vm.setEnv("BASE_SEPOLIA_CL_FACTORY_1", vm.toString(makeAddr("cl1")));
        vm.setEnv("BASE_SEPOLIA_CL_FACTORY_2", vm.toString(makeAddr("cl2")));
        bytes memory f = address(new MockCLFactory()).code;
        vm.etch(makeAddr("cl1"), f);
        vm.etch(makeAddr("cl2"), f);
        vm.setEnv("BASE_SEPOLIA_SEQUENCER_FEED", vm.toString(makeAddr("sequencer")));
    }

    function _fixture(string memory name) internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/test/fixtures/stocks.", name, ".json");
    }

    function test_deployV1_wiresAndVerifies() public {
        vm.chainId(84532);
        _sepoliaEnv();
        DeployV1.V1 memory v = st.deployV1(address(st), treasury, 100);
        st.verifyV1(v, address(st), treasury, 100);

        Redeemer r = Redeemer(payable(v.stack.redeemer));
        assertEq(r.feeSink(), treasury, "feeSink = Treasury Safe");
        assertEq(YolkoMinter(v.stack.yolkoMinter).protocolRewards(), v.protocolRewards, "fee into our ProtocolRewards");
        assertEq(r.minter(), v.stack.yolkoMinter);
        assertEq(r.registry(), v.registry);
        assertEq(YolkoRegistry(v.registry).owner(), address(st), "registry owner = deployer");
        YolkoDrop impl = YolkoDrop(v.stack.impl);
        assertEq(impl.controller(), v.stack.controller, "D91: impl wired to the controller");
        assertEq(impl.minter(), v.stack.yolkoMinter);
        assertEq(impl.redeemer(), v.stack.redeemer);
        assertEq(impl.payeeInitCodeHash(), r.walletInitCodeHash(), "royalty payee = Redeemer payee");
        assertEq(DropController(v.stack.controller).impl(), v.stack.impl);
    }

    /// FR-7: the post-deploy read rebuilds every address from the deployer's start nonce
    /// (the order deployV1 creates in) and verifies the deployed state, not a simulation.
    function test_FR7_deployedV1_rebuildsAddressesFromStartNonce() public {
        vm.chainId(84532);
        _sepoliaEnv();
        uint256 start = vm.getNonce(address(st));
        DeployV1.V1 memory v = st.deployV1(address(st), treasury, 100);
        DeployV1.V1 memory got = st.deployedV1(address(st), start);
        assertEq(keccak256(abi.encode(got)), keccak256(abi.encode(v)), "same addresses as deployV1");
        st.verifyV1(got, address(st), treasury, 100);
    }

    function test_FR7_deployedV1_wrongStartNonce_reverts() public {
        vm.chainId(84532);
        _sepoliaEnv();
        uint256 start = vm.getNonce(address(st));
        st.deployV1(address(st), treasury, 100);
        vm.expectRevert(); // start + 1: the 11th address has no code yet
        st.deployedV1(address(st), start + 1);
        vm.expectRevert(); // start - 1: nothing was created at that nonce
        st.deployedV1(address(st), start - 1);
    }

    function test_deployV1_verifyCatchesWrongTreasury() public {
        vm.chainId(84532);
        _sepoliaEnv();
        DeployV1.V1 memory v = st.deployV1(address(st), treasury, 100);
        // Another treasury: the first read-back to differ is the Redeemer's feeSink (= Treasury in v1).
        address other = makeAddr("other-safe");
        vm.expectRevert(abi.encodeWithSelector(Deploy721Stack.Miswired.selector, "redeemer.feeSink", other, treasury));
        st.verifyV1(v, address(st), other, 100);
    }

    /// A leftover env (e.g. a Sepolia WETH in the shell) must never rewire Base's
    /// immutable swap addresses: Base takes no env overrides.
    function test_chainSwap_baseIgnoresEnv() public {
        _sepoliaEnv();
        vm.setEnv("WETH", vm.toString(makeAddr("stale-weth")));
        vm.chainId(8453);
        Redeemer.SwapConfig memory s = st.chainSwap(address(1), 100);
        assertEq(s.weth, 0x4200000000000000000000000000000000000006);
        assertEq(s.usdc, 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        assertEq(s.ethUsdFeed, 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70);
        assertEq(s.clFactory1, 0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A);
        assertEq(s.clFactory2, 0x9CB220581b91b0C83223012FE69688b92aD07a76);
        assertEq(s.sequencerFeed, 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433);
    }

    /// AUD-04: Sepolia has no built-in sequencer feed; an unset one must not deploy.
    /// Tested on the validator, not via setEnv: env is process-wide and tests run in parallel.
    function test_AUD04_requireSwapSet_rejectsUnsetSequencerFeed() public {
        vm.chainId(8453);
        Redeemer.SwapConfig memory s = st.chainSwap(address(1), 100);
        st.requireSwapSet(s);
        s.sequencerFeed = address(0);
        vm.expectRevert(abi.encodeWithSignature("SwapMiswired(string)", "sequencerFeed(unset)"));
        st.requireSwapSet(s);
    }

    function test_deployV1_unknownChainFailsClosed() public {
        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSignature("UnknownChain(uint256)", 1));
        st.deployV1(address(st), treasury, 100);
    }

    function test_loadStocks_parsesFixture() public view {
        DeployV1.StockEntry[] memory s = st.loadStocks(_fixture("ok"), 31337);
        assertEq(s.length, 2);
        assertEq(s[0].symbol, "AAAc");
        assertEq(s[0].token, address(0xA0001));
        assertEq(s[0].feed, address(0xF0001));
        assertEq(s[0].tier, 1);
        assertEq(s[0].maxSlippageBps, 150);
        assertEq(s[0].maxClaimUSDC, 250_000e6);
        assertEq(s[1].tier, 2);
        assertEq(s[1].maxClaimUSDC, type(uint128).max, "decimal string keeps full uint128 precision");
    }

    function test_loadStocks_unsetValueReverts() public {
        vm.expectRevert(abi.encodeWithSelector(DeployV1.StockUnset.selector, "AAAc", "maxClaimUSDC"));
        st.loadStocks(_fixture("unset"), 31337);
    }

    function test_loadStocks_chainMismatchReverts() public {
        vm.expectRevert(abi.encodeWithSelector(DeployV1.ConfigChainMismatch.selector, 8453, 31337));
        st.loadStocks(_fixture("ok"), 8453);
    }

    function test_loadStocks_emptyIsAllowed() public view {
        assertEq(st.loadStocks(_fixture("empty"), 31337).length, 0);
    }

    /// The shipped Base file lists the 8 Tier A pairs (7 from S3/S4, ANTc from S4b 2026-11-21);
    /// policy values are the user's.
    function test_shippedBaseConfig_listsTierA() public view {
        string memory json = vm.readFile(st.configPath(8453));
        assertEq(vm.parseJsonUint(json, ".chainId"), 8453);
        DeployV1.StockEntry[] memory s = st.parseStocks(json);
        assertEq(s.length, 15); // 8 -> 15 with the S81 stock expansion; ANTc and NVDAc moved to indices 2 and 9
        assertEq(s[2].symbol, "ANTc");
        assertEq(s[2].token, 0xb20000000000000000000016e38FD364d271Ba28);
        assertEq(s[2].feed, 0xeEDc7412E991a3F2BD693eb2aC7fB0F27d4660dA);
        assertEq(s[9].symbol, "NVDAc");
        assertEq(s[9].token, 0xb20000000000000000000078ee7ce2fE4908108C);
        assertEq(s[9].feed, 0x04689a41629776563E6822F76f2e57D148d28513);
        for (uint256 i; i < s.length; i++) {
            assertEq(s[i].tier, 1);
            assertEq(uint160(s[i].token) >> 144, 0xb200, "B20 address prefix");
        }
    }

    /// Policy values (user decisions 2026-11-19): maxSlippageBps = 100 (P6, S18f), maxClaimUSDC =
    /// uint128 max (no cap). loadStocks runs the same unset/bounds check runV1 does.
    function test_shippedBaseConfig_policyValuesSet() public view {
        DeployV1.StockEntry[] memory s = st.loadStocks(st.configPath(8453), 8453);
        assertEq(s.length, 15);
        for (uint256 i; i < s.length; i++) {
            assertEq(s[i].maxSlippageBps, 100, s[i].symbol);
            assertEq(s[i].maxClaimUSDC, type(uint128).max, s[i].symbol);
        }
    }

    /// User decision 2026-12-02 (F7, dfa5793): the Base Sepolia list follows addresses[84532],
    /// i.e. stack 2's 8 mock stocks (S52). They are mocks, never Tier A B20 addresses.
    function test_shippedSepoliaConfig_isStack2Mocks() public view {
        string memory json = vm.readFile(st.configPath(84532));
        assertEq(vm.parseJsonUint(json, ".chainId"), 84532);
        DeployV1.StockEntry[] memory s = st.loadStocks(st.configPath(84532), 84532);
        assertEq(s.length, 8);
        for (uint256 i; i < s.length; i++) {
            assertTrue(uint160(s[i].token) >> 144 != 0xb200, "mock, not a B20");
            assertTrue(s[i].feed != address(0), s[i].symbol);
        }
    }
}
