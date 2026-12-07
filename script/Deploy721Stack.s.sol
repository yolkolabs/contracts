// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TreasuryCheck} from "./TreasuryCheck.sol";
import {Redeemer} from "../src/Redeemer.sol";
import {StockConverter} from "../src/StockConverter.sol";
import {DropController} from "../src/DropController.sol";
import {YolkoMinter} from "../src/YolkoMinter.sol";
import {YolkoDrop} from "../src/YolkoDrop.sol";

/// Deploy order for the stock-backed lean 721 (D17, D21, D24, D28, D69, D91):
///   1. Redeemer(controller = PREDICTED DropController, minter = PREDICTED YolkoMinter, feeSink, swap)
///   2. YolkoDrop impl(PREDICTED DropController, PREDICTED YolkoMinter, Redeemer,
///      payeeInitCodeHash = Redeemer.walletInitCodeHash()); every drop is an EIP-1167 clone of it
///   3. YolkoMinter(controller = PREDICTED DropController, Redeemer, ProtocolRewards, Treasury, swap)
///   4. DropController(impl, Redeemer, YolkoMinter)
/// The Redeemer <-> YolkoMinter <-> DropController cycles (each holds the others
/// immutably) are broken by nonce prediction: every contract here is created by ONE
/// address (`deployer`: the broadcasting EOA, or this contract in tests) with plain
/// CREATE and nothing else bumps its nonce in between. Nonces and final addresses
/// are asserted, so a drift reverts before the controller exists (what was deployed
/// is then wasted gas, not a live miswiring: none of it has an admin).
///
/// Prerequisites: L0 ProtocolRewards (from DeployV1.runV1, which checks the Treasury; a bare
/// DeployL0_1155.run checks it too since CR-26), YolkoRegistry with the Tier A allowlist.
/// Run (simulate first): forge script script/Deploy721Stack.s.sol --rpc-url base
/// Env: DEPLOYER_ADDRESS, TREASURY_SAFE, TREASURY_OWNER, TREASURY_THRESHOLD (FR-6), PROTOCOL_REWARDS, FEE_SINK, STOCK_REGISTRY,
/// ETH_MAX_SLIPPAGE_BPS; on Base (8453) the swap addresses are the A19/S3 constants,
/// on Base Sepolia BASE_SEPOLIA_{WETH,USDC,ETH_USD_FEED,CL_FACTORY_1,CL_FACTORY_2,SEQUENCER_FEED}
/// are required; any other chain reverts (see chainSwap).
contract Deploy721Stack is Script {
    /// Plain CREATEs of deployStack, in order: Redeemer, impl, YolkoMinter, DropController.
    uint256 constant STACK_CREATES = 4;

    struct Params {
        address treasury; // YolkoMinter treasury: the whole 721 mint fee (D92)
        address protocolRewards;
        address feeSink;
        Redeemer.SwapConfig swap;
    }

    struct Stack {
        address redeemer;
        address controller;
        address yolkoMinter;
        address impl; // YolkoDrop; every drop is a 45-byte EIP-1167 clone of it
    }

    error NonceDrift(uint256 want, uint256 got);
    error UnknownChain(uint256 chainId);
    error SwapMiswired(string what);
    error SlippageOutOfBand(uint256 bps);
    error Miswired(string what, address want, address got);
    error CreateFailed(string name);

    function runStack() external returns (Stack memory s) {
        Params memory p = paramsFromEnv();
        address deployer = vm.envAddress("DEPLOYER_ADDRESS");
        TreasuryCheck.check(p.treasury, deployer, vm.envAddress("TREASURY_OWNER"), vm.envUint("TREASURY_THRESHOLD")); // CR-18, FR-6
        if (p.feeSink != p.treasury) {
            TreasuryCheck.check(p.feeSink, deployer, vm.envAddress("TREASURY_OWNER"), vm.envUint("TREASURY_THRESHOLD"));
        }
        vm.startBroadcast(deployer);
        s = deployStack(p, deployer);
        vm.stopBroadcast();
        verifyStack(s, p);
        logStack(s, p);
    }

    function paramsFromEnv() public view returns (Params memory p) {
        p.treasury = vm.envAddress("TREASURY_SAFE");
        p.protocolRewards = vm.envAddress("PROTOCOL_REWARDS");
        p.feeSink = vm.envAddress("FEE_SINK");
        p.swap = chainSwap(vm.envAddress("STOCK_REGISTRY"), ethSlippageFromEnv());
    }

    /// D39 (AUD-06): the raw value is range-checked BEFORE the uint16 cast, which
    /// would otherwise wrap e.g. 65_636 to 100. Same band as the Redeemer constructor.
    function ethSlippageFromEnv() public view returns (uint16) {
        uint256 raw = vm.envUint("ETH_MAX_SLIPPAGE_BPS");
        if (raw < 50 || raw > 300) revert SlippageOutOfBand(raw);
        return uint16(raw);
    }

    /// Swap wiring for this chain (chain-scoping, fail-closed). Base (8453) takes the
    /// A19/S3 constants and NO env override: a leftover env value would otherwise be
    /// baked into the Redeemer's immutables. Base Sepolia reads only BASE_SEPOLIA_*
    /// names, so no unprefixed or other-chain variable can reach either chain.
    function chainSwap(address registry, uint16 ethMaxSlippageBps) public view returns (Redeemer.SwapConfig memory s) {
        s.registry = registry;
        s.ethMaxSlippageBps = ethMaxSlippageBps;
        if (block.chainid == 8453) {
            s.weth = 0x4200000000000000000000000000000000000006;
            s.usdc = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
            s.ethUsdFeed = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
            s.clFactory1 = 0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A;
            s.clFactory2 = 0x9CB220581b91b0C83223012FE69688b92aD07a76;
            s.sequencerFeed = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433; // L2 Sequencer Uptime Status Feed
        } else if (block.chainid == 84532) {
            s.weth = vm.envAddress("BASE_SEPOLIA_WETH");
            s.usdc = vm.envAddress("BASE_SEPOLIA_USDC");
            s.ethUsdFeed = vm.envAddress("BASE_SEPOLIA_ETH_USD_FEED");
            s.clFactory1 = vm.envAddress("BASE_SEPOLIA_CL_FACTORY_1");
            s.clFactory2 = vm.envAddress("BASE_SEPOLIA_CL_FACTORY_2");
            s.sequencerFeed = vm.envAddress("BASE_SEPOLIA_SEQUENCER_FEED");
        } else {
            revert UnknownChain(block.chainid);
        }
        requireSwapSet(s);
    }

    /// Fail-closed on an unset address (an empty Sepolia env must not reach the Redeemer).
    function requireSwapSet(Redeemer.SwapConfig memory s) public pure {
        if (s.weth == address(0)) revert SwapMiswired("weth(unset)");
        if (s.usdc == address(0)) revert SwapMiswired("usdc(unset)");
        if (s.ethUsdFeed == address(0)) revert SwapMiswired("ethUsdFeed(unset)");
        if (s.clFactory1 == address(0)) revert SwapMiswired("clFactory1(unset)");
        if (s.clFactory2 == address(0)) revert SwapMiswired("clFactory2(unset)");
        if (s.sequencerFeed == address(0)) revert SwapMiswired("sequencerFeed(unset)");
    }

    function deployStack(Params memory p, address deployer) public returns (Stack memory s) {
        uint256 n = vm.getNonce(deployer);
        address mnt = vm.computeCreateAddress(deployer, n + 2);
        address ctl = vm.computeCreateAddress(deployer, n + 3);
        Redeemer r = new Redeemer(ctl, mnt, p.feeSink, p.swap);
        s.redeemer = address(r);
        s.impl = address(new YolkoDrop(ctl, mnt, address(r), r.walletInitCodeHash()));
        uint256 got = vm.getNonce(deployer);
        if (got != n + 2) revert NonceDrift(n + 2, got);
        s.yolkoMinter = address(
            new YolkoMinter(
                ctl,
                address(r),
                p.protocolRewards,
                p.treasury,
                p.swap.usdc,
                p.swap.weth,
                p.swap.clFactory1,
                p.swap.clFactory2
            )
        );
        _eq("yolkoMinter(predicted)", mnt, s.yolkoMinter);
        s.controller = address(new DropController(s.impl, address(r), s.yolkoMinter));
        _eq("controller(predicted)", ctl, s.controller);
    }

    /// Reads every wire back from chain; the parameter dump is read twice (CLAUDE.md).
    function verifyStack(Stack memory s, Params memory p) public view {
        Redeemer r = Redeemer(payable(s.redeemer));
        DropController c = DropController(s.controller);
        YolkoDrop impl = YolkoDrop(s.impl);
        _eq("impl.controller", s.controller, impl.controller());
        _eq("impl.minter", s.yolkoMinter, impl.minter());
        _eq("impl.redeemer", s.redeemer, impl.redeemer());
        if (impl.payeeInitCodeHash() != r.walletInitCodeHash()) revert SwapMiswired("impl.payeeInitCodeHash");
        _eq("redeemer.controller", s.controller, r.controller());
        _eq("redeemer.minter", s.yolkoMinter, r.minter());
        _eq("redeemer.feeSink", p.feeSink, r.feeSink());
        _eq("redeemer.registry", p.swap.registry, r.registry());
        _eq("redeemer.weth", p.swap.weth, r.weth());
        _eq("redeemer.usdc", p.swap.usdc, r.usdc());
        // P24: the swap wiring lives in the converter the Redeemer built (its second CREATE,
        // after the wallet impl).
        StockConverter cv = StockConverter(r.converter());
        _eq("redeemer.converter(create#2)", vm.computeCreateAddress(s.redeemer, 2), address(cv));
        _eq("converter.redeemer", s.redeemer, cv.redeemer());
        _eq("converter.registry", p.swap.registry, cv.registry());
        _eq("converter.weth", p.swap.weth, cv.weth());
        _eq("converter.usdc", p.swap.usdc, cv.usdc());
        _eq("converter.ethUsdFeed", p.swap.ethUsdFeed, cv.ethUsdFeed());
        _eq("converter.clFactory1", p.swap.clFactory1, cv.clFactory1());
        _eq("converter.clFactory2", p.swap.clFactory2, cv.clFactory2());
        _eq("converter.sequencerFeed", p.swap.sequencerFeed, cv.sequencerFeed());
        if (cv.ethMaxSlippageBps() != p.swap.ethMaxSlippageBps) revert SwapMiswired("ethMaxSlippageBps");
        _eq("controller.impl", s.impl, c.impl());
        _eq("controller.redeemer", s.redeemer, c.redeemer());
        _eq("controller.yolkoMinter", s.yolkoMinter, c.yolkoMinter());
        YolkoMinter m = YolkoMinter(s.yolkoMinter);
        _eq("yolkoMinter.controller", s.controller, m.controller());
        _eq("yolkoMinter.redeemer", s.redeemer, m.redeemer());
        _eq("yolkoMinter.protocolRewards", p.protocolRewards, m.protocolRewards());
        _eq("yolkoMinter.treasury", p.treasury, m.treasury());
        // D101: deploy-time value only; holds until the treasury hands it on (setFeeWaiverAdmin).
        _eq("yolkoMinter.feeWaiverAdmin", p.treasury, m.feeWaiverAdmin());
        _eq("yolkoMinter.usdc", p.swap.usdc, m.usdc());
        _eq("yolkoMinter.weth", p.swap.weth, m.weth());
        _eq("yolkoMinter.clFactory1", p.swap.clFactory1, m.clFactory1());
        _eq("yolkoMinter.clFactory2", p.swap.clFactory2, m.clFactory2());
        _eq("yolkoMinter.converter", address(cv), m.converter()); // P40: feed floor
        // MR-6 (P29): both read the factories' CREATE2 pool impls. On Base an impl of 0
        // would silently fall back to getPool; the local mock factories have none, and Base
        // Sepolia's factories were not read (Internal 13 is mainnet only).
        _eq("yolkoMinter.poolImpl1", cv.poolImpl1(), m.poolImpl1());
        _eq("yolkoMinter.poolImpl2", cv.poolImpl2(), m.poolImpl2());
        if (block.chainid == 8453 && (cv.poolImpl1() == address(0) || cv.poolImpl2() == address(0))) {
            revert SwapMiswired("converter.poolImpl");
        }
    }

    /// D69/D91 per-drop wiring, read back from chain: the drop is a 45-byte EIP-1167 clone
    /// of the stack's impl (so minter, redeemer and payee hash are the impl's), its royalty
    /// receiver is the Redeemer's payee (Pre-Mortem 1), the display owner is the creator, and
    /// the sale lives in YolkoMinter. Same wires as Redeemer.register's DropMiswired check
    /// (parity). Run after a createDrop (first drop at deploy, every test that creates one).
    function verifyDrop(Stack memory s, address drop) public view {
        if (keccak256(drop.code) != keccak256(cloneRuntime(s.impl))) revert SwapMiswired("drop.notCloneOfImpl");
        Redeemer r = Redeemer(payable(s.redeemer));
        (address payee,) = YolkoDrop(drop).royaltyInfo(1, 0);
        _eq("drop.royaltyReceiver(1)", r.payeeOf(drop, 1), payee);
        _eq("drop.owner", r.creatorOf(drop), YolkoDrop(drop).owner());
        if (YolkoMinter(s.yolkoMinter).saleOf(drop).end == 0) revert SwapMiswired("drop.yolkoMinterSale"); // D79: price 0 = free
    }

    /// EIP-1167 minimal proxy runtime (45 bytes) delegating to `impl` (OZ Clones layout).
    function cloneRuntime(address impl) public pure returns (bytes memory) {
        return abi.encodePacked(hex"363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3");
    }

    function logStack(Stack memory s, Params memory p) public view {
        console2.log("Redeemer               ", s.redeemer);
        console2.log("StockConverter         ", Redeemer(payable(s.redeemer)).converter());
        console2.log("YolkoDrop impl         ", s.impl);
        console2.log("DropController         ", s.controller);
        console2.log("YolkoMinter            ", s.yolkoMinter);
        console2.log("YolkoRegistry      ", p.swap.registry);
        console2.log("feeSink                ", p.feeSink);
        console2.log("sequencerFeed          ", p.swap.sequencerFeed);
        console2.log("ethMaxSlippageBps      ", p.swap.ethMaxSlippageBps);
    }

    function _eq(string memory what, address want, address got) internal pure {
        if (want != got) revert Miswired(what, want, got);
    }
}
