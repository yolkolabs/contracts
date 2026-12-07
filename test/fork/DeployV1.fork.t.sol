// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseFork} from "../utils/BaseFork.sol";
import {Test} from "forge-std/Test.sol";
import {DeployV1} from "../../script/DeployV1.s.sol";
import {Redeemer} from "../../src/Redeemer.sol";

/// v1 deploy on a Base fork with the default A19/S3 swap wiring, and the shipped
/// allowlist config's tokens and feeds checked against Base state.
contract DeployV1ForkTest is Test {
    DeployV1 st;
    bool fork;

    function setUp() public {
        fork = vm.envOr("BASE_FORK", false);
        if (!fork) return;
        BaseFork.select();
        st = new DeployV1();
    }

    modifier onFork() {
        if (!fork) {
            vm.skip(true);
            return;
        }
        _;
    }

    function test_fork_deployV1() public onFork {
        address treasury = makeAddr("treasury-safe");
        DeployV1.V1 memory v = st.deployV1(address(st), treasury, 100);
        st.verifyV1(v, address(st), treasury, 100);
        Redeemer r = Redeemer(payable(v.stack.redeemer));
        assertEq(r.weth(), 0x4200000000000000000000000000000000000006);
        assertEq(r.usdc(), 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
    }

    function test_fork_shippedConfigOnChain() public onFork {
        DeployV1.StockEntry[] memory s = st.parseStocks(vm.readFile(st.configPath(8453)));
        st.checkStocksOnChain(s); // token has code, feed has code and 8 decimals
    }
}
