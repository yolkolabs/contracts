// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {YolkoBuyback} from "../../src/YolkoBuyback.sol";
import {MockCLPool, MockCLFactory} from "../utils/MockCL.sol";
import {MockUSDC, MockWETH} from "../utils/MockTokens.sol";
import {MockYolko, MockConverterView, MockPoolManager} from "../utils/BuybackMocks.sol";

/// Random fee deposits, keeper buybacks (any size, any minOut), owner sweeps, stranger calls
/// and pool price moves. Ghosts count every USDC in and out.
contract BuybackHandler is Test {
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    YolkoBuyback public bb;
    MockUSDC public usdc;
    MockYolko public yolko;
    MockPoolManager public pm;
    address public safe;
    address public keeper;

    uint256 public gIn;
    uint256 public gSpent;
    uint256 public gSwept;
    uint256 public gBurned;
    uint256 public gOverCapOk; // must stay 0
    uint256 public gLastOk; // timestamp of the last successful buyback

    constructor(YolkoBuyback b, MockUSDC u, MockYolko y, MockPoolManager p, address s, address k) {
        (bb, usdc, yolko, pm, safe, keeper) = (b, u, y, p, s, k);
    }

    function deposit(uint256 a) external {
        a = bound(a, 0, 3_000e6);
        usdc.mint(address(bb), a);
        gIn += a;
    }

    function buyback(uint256 usdcIn, uint256 minOut) external {
        usdcIn = bound(usdcIn, 0, 1_500e6);
        minOut = bound(minOut, 0, 1e24); // reaches both sides of the achievable out
        vm.prank(keeper);
        try bb.buybackAndBurn(usdcIn, minOut, block.timestamp) returns (uint256 out) {
            if (usdcIn > bb.MAX_PER_CALL() || minOut == 0 || out < minOut) gOverCapOk++;
            if (gLastOk != 0 && block.timestamp < gLastOk + bb.MIN_INTERVAL()) gOverCapOk++; // S96
            gLastOk = block.timestamp;
            gSpent += usdcIn;
            gBurned += out;
        } catch {}
    }

    function wait(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 0, 2 hours));
    }

    function strangerBuyback(address who, uint256 usdcIn) external {
        vm.assume(who != keeper);
        vm.prank(who);
        try bb.buybackAndBurn(bound(usdcIn, 1, 1_000e6), 1, block.timestamp) {
            gOverCapOk++;
        } catch {}
    }

    function strangerSweep(address who) external {
        vm.assume(who != safe);
        vm.prank(who);
        try bb.sweep(address(usdc), who) {
            gOverCapOk++;
        } catch {}
    }

    function ownerSweep() external {
        uint256 bal = usdc.balanceOf(address(bb));
        vm.prank(safe);
        bb.sweep(address(usdc), safe);
        gSwept += bal;
    }

    function movePrice(uint256 r) external {
        pm.setRate(bound(r, 1e18, 1e26));
    }
}

contract YolkoBuybackInvariant is Test {
    BuybackHandler h;
    YolkoBuyback bb;
    MockUSDC usdc;
    MockWETH weth;
    MockYolko yolko;

    function setUp() public {
        usdc = new MockUSDC();
        weth = new MockWETH();
        yolko = new MockYolko();
        MockCLFactory f1 = new MockCLFactory();
        MockCLPool ethPool = new MockCLPool(address(usdc), address(weth), 100, 1e12, 3000);
        f1.register(ethPool);
        vm.deal(address(this), 1_000_000 ether);
        weth.deposit{value: 1_000_000 ether}();
        weth.transfer(address(ethPool), 1_000_000 ether);
        MockConverterView conv = new MockConverterView(address(usdc), address(weth), address(f1), address(new MockCLFactory()));
        MockPoolManager pm = new MockPoolManager(address(weth), address(yolko), 50_000_000e18);
        yolko.mint(address(pm), 1e40);
        address safe = makeAddr("safe");
        address keeper = makeAddr("keeper");
        bb = new YolkoBuyback(safe, keeper, address(conv), address(ethPool), address(pm), address(yolko), address(0x4444), 0x800000, 200);
        h = new BuybackHandler(bb, usdc, yolko, pm, safe, keeper);
        targetContract(address(h));
    }

    /// USDC leaves only through a buyback (exactly usdcIn) or an owner sweep.
    function invariant_usdcConserved() public view {
        assertEq(usdc.balanceOf(address(bb)), h.gIn() - h.gSpent() - h.gSwept());
    }

    /// The on-chain totals match every successful buyback.
    function invariant_totalsMatch() public view {
        assertEq(bb.totalUsdcSpent(), h.gSpent());
        assertEq(bb.totalYolkoBurned(), h.gBurned());
    }

    /// Every bought YOLKO is at DEAD; nothing stays here.
    function invariant_burnedAtDead_nothingHeld() public view {
        assertEq(yolko.balanceOf(bb.DEAD()), h.gBurned());
        assertEq(yolko.balanceOf(address(bb)), 0);
        assertEq(weth.balanceOf(address(bb)), 0);
    }

    /// Coverage, directed: the handler's buyback path reaches a success (it is not only reverts). Not an
    /// afterInvariant check: one random run of 200 calls may legitimately never deposit and buy back.
    function test_handlerBuybackReachesSuccess() public {
        h.deposit(1_000e6);
        h.buyback(500e6, 1);
        assertGt(h.gSpent(), 0);
        assertGt(h.gBurned(), 0);
        assertEq(bb.totalUsdcSpent(), h.gSpent());
    }

    /// No buyback over the cap, without minOut or below it; no stranger buyback or sweep.
    function invariant_guardsHold() public view {
        assertEq(h.gOverCapOk(), 0);
    }
}
