// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {YolkoBuyback} from "../../src/YolkoBuyback.sol";
import {CLPools} from "../../src/lib/CLPools.sol";

/// D112 step 1 on Base: the real route (USDC -> WETH CL1 ts100 -> YOLKO v4 hook pool -> DEAD) at
/// the S95 §A6 block. Run: BASE_FORK=true forge test --match-contract YolkoBuybackFork (proxy up).
contract YolkoBuybackForkTest is Test {
    uint256 constant B0 = 71_685_208; // S95 §A6
    uint256 constant USDC_BALANCE_SLOT = 9; // FiatTokenV2_2 (S18)

    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant CONVERTER = 0x9403F50460286d7Ca009EFE7Eeac3de723528294; // v1 StockConverter (S90)
    address constant ETH_POOL = 0xb2cc224c1c9feE385f8ad6a55b4d94E92359DC59; // CL1 ts100 USDC/WETH
    address constant BNKR_POOL = 0xCfddb3690Fa5782c0De447eD62A502Da65E9ce00; // CL2 ts200 WETH/BNKR
    address constant POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address constant YOLKO = 0xEE11CD2B5e41b3ECDf9E507Fb8E495236C9819d9;
    address constant YOLKO_HOOK = 0xf8Df392d399aF9c1235B02e5df8c56fEdb7978Cc;
    uint24 constant YOLKO_FEE = 0x800000; // dynamic
    int24 constant YOLKO_TS = 200;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    bool fork;
    YolkoBuyback bb;
    address safe = makeAddr("safe");
    address keeper = makeAddr("keeper");

    function setUp() public {
        fork = vm.envOr("BASE_FORK", false);
        if (!fork) return;
        vm.createSelectFork("base", B0);
        bb = new YolkoBuyback(safe, keeper, CONVERTER, ETH_POOL, POOL_MANAGER, YOLKO, YOLKO_HOOK, YOLKO_FEE, YOLKO_TS);
    }

    modifier onlyFork() {
        if (!fork) {
            vm.skip(true);
            return;
        }
        _;
    }

    /// A plain USDC transfer in (the marketplace fee consideration item / the Safe's R3 forward).
    function _fund(uint256 amount) internal {
        address payer = makeAddr("payer");
        vm.store(USDC, keccak256(abi.encode(payer, USDC_BALANCE_SLOT)), bytes32(amount));
        vm.prank(payer);
        IERC20(USDC).transfer(address(bb), amount);
    }

    /// What `usdcIn` would buy now (the keeper's eth_call quote), state rolled back.
    function _quote(uint256 usdcIn) internal returns (uint256 out) {
        uint256 snap = vm.snapshotState();
        if (IERC20(USDC).balanceOf(address(bb)) < usdcIn) _fund(usdcIn);
        vm.prank(keeper);
        out = bb.buybackAndBurn(usdcIn, 1, block.timestamp);
        vm.revertToState(snap);
    }

    function test_buyback1000_atQuoteMinus1pct() public onlyFork {
        _fund(1_000e6);
        uint256 unit = _quote(1e6);
        uint256 q = _quote(1_000e6);
        uint256 minOut = q * 99 / 100;
        uint256 dead0 = IERC20(YOLKO).balanceOf(DEAD);
        uint256 g = gasleft();
        vm.prank(keeper);
        uint256 out = bb.buybackAndBurn(1_000e6, minOut, block.timestamp);
        g -= gasleft();
        assertEq(out, q); // same block, same route: the quote is exact
        assertEq(IERC20(YOLKO).balanceOf(DEAD) - dead0, out);
        assertEq(IERC20(USDC).balanceOf(address(bb)), 0);
        assertEq(IERC20(WETH).balanceOf(address(bb)), 0);
        assertEq(IERC20(YOLKO).balanceOf(address(bb)), 0);
        // S95 §A6: ~4.29% impact at 1,000 USD on the v4 leg; the CL1 leg adds little.
        uint256 impactBps = 10_000 - out * 10_000 / (unit * 1_000);
        console2.log(
            string.concat(
                "buyback_fork usdc_in=1000000000 yolko_out=", vm.toString(out), " impact_bps=", vm.toString(impactBps),
                " gas=", vm.toString(g)
            )
        );
        assertGt(impactBps, 300);
        assertLt(impactBps, 600);
    }

    /// K9: 2,500 USDC in one day = 1,000 + 1,000 + 500, each with its own fresh quote.
    function test_parts_sameDay() public onlyFork {
        _fund(2_500e6);
        uint256[3] memory parts = [uint256(1_000e6), 1_000e6, 500e6];
        uint256 total;
        uint256 dead0 = IERC20(YOLKO).balanceOf(DEAD);
        uint256 t = block.timestamp; // via-IR may reuse a cached block.timestamp after vm.warp
        uint256 n = block.number;
        for (uint256 i; i < 3; i++) {
            uint256 q = _quote(parts[i]);
            vm.prank(keeper);
            total += bb.buybackAndBurn(parts[i], q * 99 / 100, t);
            n += 1800; // S96: one buyback per hour
            t += 3600;
            vm.roll(n);
            vm.warp(t);
        }
        assertEq(IERC20(YOLKO).balanceOf(DEAD) - dead0, total);
        assertEq(IERC20(USDC).balanceOf(address(bb)), 0);
    }

    function test_minOutAboveAchievable_reverts() public onlyFork {
        _fund(100e6);
        uint256 q = _quote(100e6);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BelowMinOut.selector, q, q + 1));
        bb.buybackAndBurn(100e6, q + 1, block.timestamp);
        assertEq(IERC20(USDC).balanceOf(address(bb)), 100e6);
    }

    function test_overCap_reverts() public onlyFork {
        _fund(1_001e6);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BuybackTooLarge.selector, 1_000e6 + 1));
        bb.buybackAndBurn(1_000e6 + 1, 1, block.timestamp);
    }

    function test_sweepUsdc_toSafe() public onlyFork {
        _fund(42e6);
        vm.prank(safe);
        bb.sweep(USDC, safe);
        assertEq(IERC20(USDC).balanceOf(safe), 42e6);
    }

    function test_unlockCallbackFromPoolManager_outsideUnlock_reverts() public onlyFork {
        vm.prank(POOL_MANAGER);
        vm.expectRevert(abi.encodeWithSelector(YolkoBuyback.BadCallback.selector, POOL_MANAGER));
        bb.unlockCallback(abi.encode(uint256(1e15)));
    }

    function test_constructor_rejectsWrongPool() public onlyFork {
        vm.expectRevert(); // BNKR pool is canonical but not USDC/WETH: the predicted address differs
        new YolkoBuyback(safe, keeper, CONVERTER, BNKR_POOL, POOL_MANAGER, YOLKO, YOLKO_HOOK, YOLKO_FEE, YOLKO_TS);
    }

    function test_wrongHook_reverts() public onlyFork {
        YolkoBuyback bad =
            new YolkoBuyback(safe, keeper, CONVERTER, ETH_POOL, POOL_MANAGER, YOLKO, address(0), YOLKO_FEE, YOLKO_TS);
        address payer = makeAddr("payer2");
        vm.store(USDC, keccak256(abi.encode(payer, USDC_BALANCE_SLOT)), bytes32(uint256(10e6)));
        vm.prank(payer);
        IERC20(USDC).transfer(address(bad), 10e6);
        vm.prank(keeper);
        vm.expectRevert(); // uninitialized pool key
        bad.buybackAndBurn(10e6, 1, block.timestamp);
        assertEq(IERC20(USDC).balanceOf(address(bad)), 10e6);
    }
}
