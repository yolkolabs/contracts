// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TreasuryCheck} from "./TreasuryCheck.sol";
import {YolkoBuyback} from "../src/YolkoBuyback.sol";

interface IBuybackTreasurySource {
    function feeSink() external view returns (address);
    function converter() external view returns (address);
}

/// D112 Base deploy. Simulate with "forge script script/DeployYolkoBuyback.s.sol --rpc-url base".
contract DeployYolkoBuyback is Script {
    error WrongChain(uint256 chainId);
    error UnexpectedConfig();

    // S95/S96: Base v1 Redeemer, USDC/WETH CL1 ts100, then the YOLKO dynamic-fee v4 pool.
    IBuybackTreasurySource constant REDEEMER = IBuybackTreasurySource(0xAA90A8571D86B7f2Db8abeb90D72E59C34558639);
    address constant CONVERTER = 0x9403F50460286d7Ca009EFE7Eeac3de723528294;
    address constant ETH_POOL = 0xb2cc224c1c9feE385f8ad6a55b4d94E92359DC59;
    address constant POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address constant YOLKO = 0xEE11CD2B5e41b3ECDf9E507Fb8E495236C9819d9;
    address constant YOLKO_HOOK = 0xf8Df392d399aF9c1235B02e5df8c56fEdb7978Cc;
    uint24 constant YOLKO_FEE = 0x800000;
    int24 constant YOLKO_TICK_SPACING = 200;

    function run() external returns (YolkoBuyback buyback) {
        if (block.chainid != 8453) revert WrongChain(block.chainid);
        address deployer = vm.envAddress("DEPLOYER_ADDRESS");
        address treasury = vm.envAddress("TREASURY_SAFE");
        address keeper = vm.envAddress("KEEPER_ADDRESS");
        TreasuryCheck.check(treasury, deployer, vm.envAddress("TREASURY_OWNER"), 2);
        if (
            REDEEMER.feeSink() != treasury || REDEEMER.converter() != CONVERTER
                || keeper == address(0) || keeper == treasury || keeper.code.length != 0
                || YOLKO.code.length == 0 || YOLKO_HOOK.code.length == 0
        ) revert UnexpectedConfig();

        console2.log("buyback_base_block", block.number);
        console2.log("buyback_owner", treasury);
        console2.log("buyback_keeper", keeper);
        vm.startBroadcast(deployer);
        buyback = new YolkoBuyback(
            treasury, keeper, CONVERTER, ETH_POOL, POOL_MANAGER, YOLKO, YOLKO_HOOK, YOLKO_FEE, YOLKO_TICK_SPACING
        );
        vm.stopBroadcast();
        if (buyback.owner() != treasury || buyback.keeper() != keeper) revert UnexpectedConfig();
    }
}
