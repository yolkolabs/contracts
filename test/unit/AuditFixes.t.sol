// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DeployV1} from "../../script/DeployV1.s.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockCLFactory} from "../utils/MockCL.sol";

/// Regression tests for (internal doc) (plan:
/// (internal doc)). Names: test_AUD0x_*.
contract AuditFixesTest is Test {
    /// P29: the converter reads `poolImplementation()` of each factory at construction, so
    /// the dummy factories carry mock factory code (a codeless one reverts the constructor).
    function _swap(uint16 ethSlip) internal returns (Redeemer.SwapConfig memory) {
        bytes memory f = address(new MockCLFactory()).code;
        vm.etch(makeAddr("cl1"), f);
        vm.etch(makeAddr("cl2"), f);
        return Redeemer.SwapConfig(
            makeAddr("registry"),
            makeAddr("weth"),
            makeAddr("usdc"),
            makeAddr("eth-usd"),
            makeAddr("cl1"),
            makeAddr("cl2"),
            makeAddr("sequencer"),
            ethSlip
        );
    }

    function _newRedeemer(uint16 ethSlip) internal returns (Redeemer) {
        return new Redeemer(makeAddr("controller"), makeAddr("minter"), makeAddr("fee-sink"), _swap(ethSlip));
    }

    // ------------------------------------------------------------ AUD-05 (D38)

    /// The owner cannot widen a stock's slippage past 500 bps: the feed floor stays a floor.
    function test_AUD05_setStockRejectsSlippageAbove500() public {
        YolkoRegistry reg = new YolkoRegistry(address(this));
        MockB20 stock = new MockB20();
        YolkoRegistry.StockConfig memory c =
            YolkoRegistry.StockConfig(true, 1, 501, type(uint128).max, makeAddr("feed"));
        vm.expectRevert(YolkoRegistry.BadConfig.selector);
        reg.setStock(address(stock), c);
        c.allowed = false; // disallowing does not bypass the cap either
        vm.expectRevert(YolkoRegistry.BadConfig.selector);
        reg.setStock(address(stock), c);

        c.allowed = true;
        c.maxSlippageBps = 500;
        reg.setStock(address(stock), c);
        (,, uint16 slip,,) = reg.allowedStocks(address(stock));
        assertEq(slip, reg.MAX_STOCK_SLIPPAGE_BPS());
        assertEq(reg.MAX_STOCK_SLIPPAGE_BPS(), 500);
    }

    // ------------------------------------------------------------ AUD-06 (D39)

    /// P24: the band is checked by the StockConverter the Redeemer builds; its BadRate bubbles up.
    function test_AUD06_redeemerRejectsEthSlippageOutOfBand() public {
        uint16[4] memory bad = [uint16(0), 49, 301, 10_000];
        for (uint256 i; i < bad.length; i++) {
            vm.expectRevert(StockConverter.BadRate.selector);
            this.newRedeemerExt(bad[i]);
        }
        assertEq(StockConverter(_newRedeemer(50).converter()).ethMaxSlippageBps(), 50);
        assertEq(StockConverter(_newRedeemer(300).converter()).ethMaxSlippageBps(), 300);
    }

    function newRedeemerExt(uint16 ethSlip) external returns (Redeemer) {
        return _newRedeemer(ethSlip);
    }

    /// 65_636 used to wrap to 100 through uint16(...) and deploy silently.
    function test_AUD06_deployRejectsRawEnvSlippage() public {
        DeployV1 st = new DeployV1();
        string[4] memory bad = ["65636", "49", "301", "0"];
        for (uint256 i; i < bad.length; i++) {
            vm.setEnv("ETH_MAX_SLIPPAGE_BPS", bad[i]);
            vm.expectRevert();
            st.ethSlippageFromEnv();
        }
        vm.setEnv("ETH_MAX_SLIPPAGE_BPS", "100");
        assertEq(st.ethSlippageFromEnv(), 100);
    }

    function test_AUD05_deployConfigRejectsStockSlippageAbove500() public {
        DeployV1 st = new DeployV1();
        DeployV1.StockEntry memory e;
        e.symbol = "X";
        e.token = address(1);
        e.feed = address(2);
        e.tier = 1;
        e.maxSlippageBps = 501;
        e.maxClaimUSDC = 1;
        vm.expectRevert(abi.encodeWithSelector(DeployV1.StockBad.selector, "X", "maxSlippageBps"));
        st.checkEntry(e);
        e.maxSlippageBps = 500;
        st.checkEntry(e);
    }

    // ------------------------------------------------------------ AUD-04 (D39)

    function test_AUD04_constructorRejectsZeroSequencerFeed() public {
        Redeemer.SwapConfig memory s = _swap(100);
        s.sequencerFeed = address(0);
        vm.expectRevert(StockConverter.NoSequencerFeed.selector); // P24: bubbled up from the converter
        new Redeemer(makeAddr("controller"), makeAddr("minter"), makeAddr("fee-sink"), s);
    }
}

// AUD-04 through the conversion path, AUD-02/03 (D37) claim scenarios: test/unit/RedeemerStock.t.sol.
