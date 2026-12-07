// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {Deploy721Stack} from "./Deploy721Stack.s.sol";
import {TreasuryCheck} from "./TreasuryCheck.sol";
import {YolkoRegistry} from "../src/YolkoRegistry.sol";

/// v1 full deploy (D34: 721 + Redeemer + DropController + Registry; no 1155):
///   0. allowlist config `script/config/stocks.<chainId>.json` is parsed and checked
///      BEFORE any transaction (0 = unset policy value -> revert)
///   1. L0 ProtocolRewards from the D9 1155 artifact (`l0/out`): YolkoMinter pays the mint fee into it
///   2. YolkoRegistry(owner = deployer). No minter: YolkoMinter1155 is 1155 (v1.1)
///   3. Deploy721Stack: Redeemer (feeSink = Treasury Safe), YolkoDrop impl, YolkoMinter, DropController (D69, D91)
/// The allowlist itself is NOT written here: `setStock` reads the B20's `decimals()`,
/// a native precompile forge cannot execute (F25), so a forge simulation would revert.
/// It goes through `script/apply-allowlist.sh`, which simulates every `setStock` with
/// `eth_call` on a real node, sends it and reads it back. Until then createDrop
/// reverts (StockNotAllowed) and no harvest conversion runs (fail-closed).
///
/// The registry owner stays the deployer EOA; the move to the
/// Safe is a runbook step (Ownable2Step accept from the Safe).
///
/// Env: DEPLOYER_ADDRESS, TREASURY_SAFE, TREASURY_OWNER, TREASURY_THRESHOLD (FR-6), ETH_MAX_SLIPPAGE_BPS (+ Sepolia swap
/// addresses, see Deploy721Stack.chainSwap).
/// Simulate: forge script script/DeployV1.s.sol --sig 'runV1()' --rpc-url base
contract DeployV1 is Deploy721Stack {
    struct StockEntry {
        string symbol;
        address token;
        address feed;
        uint8 tier;
        uint16 maxSlippageBps;
        uint128 maxClaimUSDC;
    }

    struct V1 {
        address protocolRewards;
        address registry;
        Stack stack;
    }

    error ConfigChainMismatch(uint256 want, uint256 got);
    error StockUnset(string symbol, string field);
    error StockBad(string symbol, string field);
    error NoCode(string symbol, string field, address a);
    error Miswired721(string what);

    function runV1() external returns (V1 memory v) {
        address deployer = vm.envAddress("DEPLOYER_ADDRESS");
        address treasury = vm.envAddress("TREASURY_SAFE");
        uint16 ethSlip = ethSlippageFromEnv();
        StockEntry[] memory stocks = loadStocks(configPath(block.chainid), block.chainid);
        checkStocksOnChain(stocks);
        TreasuryCheck.check(treasury, deployer, vm.envAddress("TREASURY_OWNER"), vm.envUint("TREASURY_THRESHOLD")); // CR-18, FR-6

        vm.startBroadcast(deployer);
        v = deployV1(deployer, treasury, ethSlip);
        vm.stopBroadcast();

        verifyV1(v, deployer, treasury, ethSlip);
        logV1(v, stocks, deployer, treasury, ethSlip);
    }

    /// FR-7: the second read, from chain. `runV1`'s verifyV1 runs in forge's local
    /// simulation before broadcast; this runs without --broadcast against the live RPC
    /// after the deploy and reads deployed state (impl immutables, payee hash included).
    /// Env: DEPLOYER_ADDRESS, TREASURY_SAFE, TREASURY_OWNER, TREASURY_THRESHOLD,
    /// ETH_MAX_SLIPPAGE_BPS, V1_START_NONCE (the deployer's nonce before runV1).
    function verifyDeployed() external view returns (V1 memory v) {
        address deployer = vm.envAddress("DEPLOYER_ADDRESS");
        address treasury = vm.envAddress("TREASURY_SAFE");
        uint16 ethSlip = ethSlippageFromEnv();
        TreasuryCheck.check(treasury, deployer, vm.envAddress("TREASURY_OWNER"), vm.envUint("TREASURY_THRESHOLD"));
        v = deployedV1(deployer, vm.envUint("V1_START_NONCE"));
        verifyV1(v, deployer, treasury, ethSlip);
        logV1(v, loadStocks(configPath(block.chainid), block.chainid), deployer, treasury, ethSlip);
        console2.log("verify ok (from chain)");
    }

    /// Addresses `deployV1` creates from `start`, in its order: ProtocolRewards, Registry,
    /// then deployStack's STACK_CREATES (Redeemer, YolkoDrop impl, YolkoMinter, DropController).
    /// Reverts on a gap.
    function deployedV1(address deployer, uint256 start) public view returns (V1 memory v) {
        uint256 total = 2 + STACK_CREATES;
        if (vm.getNonce(deployer) < start + total) revert NonceDrift(start + total, vm.getNonce(deployer));
        v.protocolRewards = _at(deployer, start, "protocolRewards");
        v.registry = _at(deployer, start + 1, "registry");
        v.stack.redeemer = _at(deployer, start + 2, "redeemer");
        v.stack.impl = _at(deployer, start + 3, "impl");
        v.stack.yolkoMinter = _at(deployer, start + 4, "yolkoMinter");
        v.stack.controller = _at(deployer, start + 5, "controller");
    }

    function _at(address deployer, uint256 nonce, string memory what) internal view returns (address a) {
        a = vm.computeCreateAddress(deployer, nonce);
        if (a.code.length == 0) revert Miswired721(string.concat(what, "(no code)"));
    }

    function configPath(uint256 chainId) public view returns (string memory) {
        return string.concat(vm.projectRoot(), "/script/config/stocks.", vm.toString(chainId), ".json");
    }

    // ------------------------------------------------------------ allowlist config

    /// Parses and checks the config; reverts on a chain mismatch, an unset (0) policy
    /// value or an out-of-range one. Same rules as apply-allowlist.sh.
    function loadStocks(string memory path, uint256 chainId) public view returns (StockEntry[] memory s) {
        string memory json = vm.readFile(path);
        uint256 cid = vm.parseJsonUint(json, ".chainId");
        if (cid != chainId) revert ConfigChainMismatch(chainId, cid);
        s = parseStocks(json);
        for (uint256 i; i < s.length; i++) {
            _checkEntry(s[i]);
            for (uint256 j; j < i; j++) {
                if (s[j].token == s[i].token) revert StockBad(s[i].symbol, "token(duplicate)");
            }
        }
    }

    /// Raw parse, no policy checks (tests read the shipped file before it is filled).
    function parseStocks(string memory json) public view returns (StockEntry[] memory s) {
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".stocks[", vm.toString(n), "]"))) n++;
        s = new StockEntry[](n);
        for (uint256 i; i < n; i++) {
            string memory k = string.concat(".stocks[", vm.toString(i), "]");
            s[i].symbol = vm.parseJsonString(json, string.concat(k, ".symbol"));
            s[i].token = vm.parseJsonAddress(json, string.concat(k, ".token"));
            s[i].feed = vm.parseJsonAddress(json, string.concat(k, ".feed"));
            s[i].tier = uint8(_bounded(vm.parseJsonUint(json, string.concat(k, ".tier")), type(uint8).max));
            s[i].maxSlippageBps =
                uint16(_bounded(vm.parseJsonUint(json, string.concat(k, ".maxSlippageBps")), type(uint16).max));
            s[i].maxClaimUSDC = uint128(
                _bounded(vm.parseUint(vm.parseJsonString(json, string.concat(k, ".maxClaimUSDC"))), type(uint128).max)
            );
        }
    }

    /// Token and feed exist on this chain; the feed answers with 8 decimals (S4).
    /// The token's decimals() is NOT called here (F25); setStock checks it on a real node.
    function checkStocksOnChain(StockEntry[] memory s) public view {
        for (uint256 i; i < s.length; i++) {
            if (s[i].token.code.length == 0) revert NoCode(s[i].symbol, "token", s[i].token);
            if (s[i].feed.code.length == 0) revert NoCode(s[i].symbol, "feed", s[i].feed);
            if (IFeedDecimals(s[i].feed).decimals() != 8) revert StockBad(s[i].symbol, "feed.decimals");
        }
    }

    function checkEntry(StockEntry memory e) public pure {
        _checkEntry(e);
    }

    function _checkEntry(StockEntry memory e) internal pure {
        if (e.token == address(0)) revert StockUnset(e.symbol, "token");
        if (e.feed == address(0)) revert StockUnset(e.symbol, "feed");
        if (e.tier == 0) revert StockUnset(e.symbol, "tier");
        if (e.maxSlippageBps == 0) revert StockUnset(e.symbol, "maxSlippageBps");
        if (e.maxSlippageBps > 500) revert StockBad(e.symbol, "maxSlippageBps"); // registry MAX_STOCK_SLIPPAGE_BPS
        if (e.maxClaimUSDC == 0) revert StockUnset(e.symbol, "maxClaimUSDC");
    }

    function _bounded(uint256 x, uint256 max) internal pure returns (uint256) {
        if (x > max) revert StockBad("", "out of range");
        return x;
    }

    // ------------------------------------------------------------ deploy

    /// `deployer` creates everything with plain CREATE (Deploy721Stack's nonce
    /// prediction starts after the registry, so the two extra creates are safe).
    function deployV1(address deployer, address treasury, uint16 ethSlip) public returns (V1 memory v) {
        v.protocolRewards = _createL0_1155("ProtocolRewards");
        v.registry = address(new YolkoRegistry(deployer));
        v.stack = deployStack(_params(v, deployer, treasury, ethSlip), deployer);
    }

    function verifyV1(V1 memory v, address deployer, address treasury, uint16 ethSlip) public view {
        if (v.protocolRewards.code.length == 0) revert Miswired721("protocolRewards(no code)");
        verifyStack(v.stack, _params(v, deployer, treasury, ethSlip));
        YolkoRegistry r = YolkoRegistry(v.registry);
        _eq("registry.owner", deployer, r.owner());
        _eq("registry.pendingOwner", address(0), r.pendingOwner());
        _eq("registry.minter", address(0), r.minter()); // 1155 is v1.1 (D34)
    }

    function logV1(V1 memory v, StockEntry[] memory stocks, address deployer, address treasury, uint16 ethSlip)
        public
        view
    {
        logStack(v.stack, _params(v, deployer, treasury, ethSlip));
        console2.log("allowlist entries      ", stocks.length);
        for (uint256 i; i < stocks.length; i++) {
            console2.log(stocks[i].symbol, stocks[i].token, stocks[i].maxSlippageBps, stocks[i].maxClaimUSDC);
        }
        console2.log("NEXT: script/apply-allowlist.sh <chainId> <registry> (forge cannot run setStock, F25)");
    }

    /// feeSink = Treasury Safe: the vault is out of v1 (D34), R3 goes straight to the Safe.
    function _params(V1 memory v, address, address treasury, uint16 ethSlip)
        internal
        view
        returns (Params memory p)
    {
        p = Params(treasury, v.protocolRewards, treasury, chainSwap(v.registry, ethSlip));
    }

    function _createL0_1155(string memory name) internal returns (address a) {
        string memory art = vm.readFile(string.concat(vm.projectRoot(), "/l0/out/", name, ".json"));
        bytes memory code = vm.parseJsonBytes(art, ".creationCode");
        assembly {
            a := create(0, add(code, 0x20), mload(code))
        }
        if (a == address(0)) revert CreateFailed(name);
    }
}

interface IFeedDecimals {
    function decimals() external view returns (uint8);
}
