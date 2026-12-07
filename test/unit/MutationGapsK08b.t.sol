// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Backed721Setup} from "../utils/Backed721Setup.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {DropController} from "../../src/DropController.sol";
import {CLMath} from "../../src/interfaces/IStockSwap.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockCLPool} from "../utils/MockCL.sol";

interface ISwapCb {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// A canonical-looking pool that follows a script: pays `payOut` (leg) or the asked output (ETH
/// funding swap) first, calls the callback honestly or not at all, twice, or with a reported
/// input of its own, and records the callback's revert data, the price limit it was given and
/// the result of one scripted outside call. Funded by the test.
contract ScriptedPool {
    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;

    uint256 public payOut; // exact-in (leg) mode: output sent first
    uint256 public owedIn; // exact-out (ETH funding) mode: input the callback reports
    bool public noCallback; // never asks for its input
    bool public doubleCallback; // a second callback inside the same swap
    bool public useDelta; // exact-in mode: report `legDelta` as the input
    int256 public legDelta;
    bool public swallow; // keep the callback's revert instead of bubbling it
    uint256 public retExtra; // exact-out mode: return this much more output than delivered
    address public hookTarget;
    bytes public hookData;
    uint256 public hookValue;

    uint160 public lastLimit;
    bool public lastZfo;
    uint256 public swaps;
    bytes public err1;
    bytes public err2;
    bool public innerOk;
    bytes public innerErr;

    constructor(address a, address b, int24 ts) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        tickSpacing = ts;
    }

    address public probeTarget; // on receiving ETH (a refund), call this swap callback with `probeA0/A1`
    int256 public probeA0;
    int256 public probeA1;
    bytes public err3;

    receive() external payable {
        if (probeTarget != address(0)) {
            try ISwapCb(probeTarget).uniswapV3SwapCallback(probeA0, probeA1, "") {}
            catch (bytes memory e) {
                err3 = e;
            }
        }
    }

    function setProbe(address t, int256 a0, int256 a1) external {
        (probeTarget, probeA0, probeA1) = (t, a0, a1);
    }

    function approveUsdc(address token, address spender) external {
        IERC20(token).approve(spender, type(uint256).max);
    }

    /// The pool as the minter's caller: the ETH refund comes back to it.
    function forward(address target, bytes calldata data) external payable {
        (bool ok, bytes memory ret) = target.call{value: msg.value}(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function set(uint256 payOut_, uint256 owedIn_, bool noCb, bool dbl, bool swallow_) external {
        (payOut, owedIn, noCallback, doubleCallback, swallow) = (payOut_, owedIn_, noCb, dbl, swallow_);
    }

    function setDelta(bool on, int256 d) external {
        (useDelta, legDelta) = (on, d);
    }

    function setRetExtra(uint256 x) external {
        retExtra = x;
    }

    function setHook(address t, bytes calldata d, uint256 v) external {
        (hookTarget, hookData, hookValue) = (t, d, v);
    }

    function poke(address target, int256 a0, int256 a1) external {
        ISwapCb(target).uniswapV3SwapCallback(a0, a1, "");
    }

    function swap(address recipient, bool zfo, int256 amt, uint160 limit, bytes calldata data)
        external
        returns (int256 ra0, int256 ra1)
    {
        lastLimit = limit;
        lastZfo = zfo;
        swaps++;
        address tout = zfo ? token1 : token0;
        uint256 deliver;
        int256 inDelta;
        if (amt > 0) {
            deliver = payOut;
            inDelta = useDelta ? legDelta : amt;
        } else {
            deliver = uint256(-amt);
            inDelta = int256(owedIn);
        }
        if (hookTarget != address(0)) {
            (bool ok, bytes memory r) = hookTarget.call{value: hookValue}(hookData);
            innerOk = ok;
            innerErr = r;
        }
        if (deliver != 0) IERC20(tout).transfer(recipient, deliver);
        (int256 a0, int256 a1) = zfo ? (inDelta, -int256(deliver)) : (-int256(deliver), inDelta);
        if (!noCallback) {
            try ISwapCb(msg.sender).uniswapV3SwapCallback(a0, a1, data) {}
            catch (bytes memory e) {
                if (!swallow) {
                    assembly {
                        revert(add(e, 0x20), mload(e))
                    }
                }
                err1 = e;
            }
            if (doubleCallback) {
                try ISwapCb(msg.sender).uniswapV3SwapCallback(a0, a1, data) {}
                catch (bytes memory e) {
                    err2 = e;
                }
            }
        }
        uint256 reported = deliver + retExtra;
        (ra0, ra1) = zfo ? (inDelta, -int256(reported)) : (-int256(reported), inDelta);
    }
}

/// A third address calling the minter's swap callback from inside a swap.
contract Poker {
    bytes public err;

    function go(address minter) external {
        try ISwapCb(minter).uniswapV3SwapCallback(1e6, 1e6, "") {}
        catch (bytes memory e) {
            err = e;
        }
    }
}

/// Two ETH mints in one transaction (transient state must not leak from the first to the second).
contract TwiceBuyer {
    receive() external payable {}

    function go(YolkoMinter m, address dr, address to, address ep1, address ep2, YolkoMinter.Legs calldata l)
        external
        payable
        returns (uint256 paid1, uint256 paid2)
    {
        uint256 half = msg.value / 2;
        paid1 = m.mintWithEth{value: half}(dr, 1, to, ep1, l).paid;
        paid2 = m.mintWithEth{value: msg.value - half}(dr, 1, to, ep2, l).paid;
    }
}

/// A buyer that cannot receive ETH (no receive, no fallback): an exact budget needs no refund.
contract NoReceiveBuyer {
    function buy(YolkoMinter m, address dr, address to, address ethPool, YolkoMinter.Legs calldata l)
        external
        payable
        returns (uint256 paid)
    {
        paid = m.mintWithEth{value: msg.value}(dr, 1, to, ethPool, l).paid;
    }
}

/// K-08 (S72): the YolkoMinter mutants that survived the dar-küme run of 2026-12-05 (pre-D106
/// source). Each test names the mutant line it pins (`b9a7698:contracts/src/YolkoMinter.sol`).
contract MutationGapsK08bTest is Backed721Setup {
    address alice;
    uint256 aliceKey;
    address bob = makeAddr("bob");
    MockB20 stock2;
    MockCLPool pool2;
    address signer;
    uint256 signerKey;

    function setUp() public {
        _setUpStack();
        (alice, aliceKey) = makeAddrAndKey("alice");
        (signer, signerKey) = makeAddrAndKey("gate-signer");
        stock2 = new MockB20();
        registry.setStock(address(stock2), _stockConfig());
        pool2 = new MockCLPool(address(usdcT), address(stock2), 10, 1e8, uint256(STOCK_PRICE) / 100);
        cl1.register(pool2);
        stock2.mint(address(pool2), 1e14);
    }

    // ------------------------------------------------------------------ helpers

    function _drop2() internal returns (address dr) {
        DropController.DropParams memory p = _params();
        address[] memory st = new address[](2);
        st[0] = address(stock);
        st[1] = address(stock2);
        p.stocks = st;
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    function _legs2() internal view returns (YolkoMinter.Legs memory l) {
        l.pools = new address[](2);
        l.minStockOutPerToken = new uint256[](2);
        l.pools[0] = address(stockPool);
        l.pools[1] = address(pool2);
    }

    function _mintUsdc(address dr, address to, uint256 q, YolkoMinter.Legs memory l)
        internal
        returns (YolkoMinter.Minted memory r)
    {
        uint256 pay = uint256(minter.saleOf(dr).priceUsdc) * q;
        usdcT.mint(to, pay);
        vm.deal(to, to.balance + REWARD * q);
        vm.startPrank(to);
        usdcT.approve(address(minter), pay);
        r = minter.mintWithUsdc{value: REWARD * q}(dr, q, to, l);
        vm.stopPrank();
    }

    /// A funded scripted pool for USDC/`s` (leg) registered in CL1 at tick spacing `ts`.
    function _scripted(address a, address b, int24 ts, bool inCl2) internal returns (ScriptedPool p) {
        p = new ScriptedPool(a, b, ts);
        if (inCl2) cl2.register(MockCLPool(address(p)));
        else cl1.register(MockCLPool(address(p)));
        stock.mint(address(p), 1e14);
        usdcT.mint(address(p), 1e12);
        vm.deal(address(p), 10 ether);
    }

    function _legPool() internal returns (ScriptedPool p) {
        p = _scripted(address(usdcT), address(stock), 20, false);
    }

    function _legsOf(address pool) internal pure returns (YolkoMinter.Legs memory) {
        return _legs1(pool, 0);
    }

    function _freeDrop() internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 0;
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    function _ethBudget() internal pure returns (uint256) {
        return 0.025 ether; // 75 USDC at the mock WETH/USDC price (3000 USDC per WETH), exact-out
    }

    // ------------------------------------------------------------------ T7: minted counter (L642)

    /// L642 `minted[drop] += qty`: the counter accumulates (1, 2, 5), and the third mint's
    /// groups follow it (ids 3, 4, 5 alternate stock 0, 1, 0).
    function test_T7_mintedCounterAccumulates() public {
        address dr = _drop2();
        YolkoMinter.Legs memory l = _legs2();
        _mintUsdc(dr, alice, 1, l);
        assertEq(minter.minted(dr), 1);
        _mintUsdc(dr, alice, 1, l);
        assertEq(minter.minted(dr), 2);
        YolkoMinter.Minted memory r = _mintUsdc(dr, bob, 3, l);
        assertEq(minter.minted(dr), 5);
        assertEq(r.firstTokenId, 3);
        assertEq(r.stockIn[0], 2 * MINT_STOCK, "ids 3 and 5");
        assertEq(r.stockIn[1], MINT_STOCK, "id 4");
        assertEq(r.fallbackMask, 0);
    }

    // ------------------------------------------------------------------ T8, T11: small guards

    /// L511 `||`: either array alone with the wrong length is BadArrays.
    function test_T8_badArraysEitherArray() public {
        address dr = _drop2();
        YolkoMinter.Legs memory l = _legs2();
        l.minStockOutPerToken = new uint256[](1);
        usdcT.mint(alice, 2 * uint256(PRICE_USDC));
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(YolkoMinter.BadArrays.selector);
        minter.mintWithUsdc{value: 2 * REWARD}(dr, 2, alice, l);
        l = _legs2();
        l.pools = new address[](1);
        vm.expectRevert(YolkoMinter.BadArrays.selector);
        minter.mintWithUsdc{value: 2 * REWARD}(dr, 2, alice, l);
        vm.stopPrank();
    }

    /// L590 `qty == 0`.
    /// YolkoDrop.mint(0) reverts with the same selector, so the minter's own guard is only seen
    /// as "nothing was booked": the Redeemer is not reached.
    function test_T11_zeroQuantityReverts() public {
        vm.deal(alice, 1 ether);
        vm.expectCall(address(redeemer), abi.encodeWithSelector(redeemer.creditMint.selector), 0);
        vm.prank(alice);
        vm.expectRevert(YolkoMinter.ZeroQuantity.selector);
        minter.mintWithUsdc{value: 0}(drop, 0, alice, _legs());
    }

    /// L308 `block.timestamp >= s.start`: a gate is set before the sale opens, never at or after it.
    function test_T11_setGateAtAndAfterStartReverts() public {
        DropController.DropParams memory p = _params();
        p.saleStart = uint64(block.timestamp + 1000);
        vm.prank(creator);
        address dr = controller.createDrop(p);
        uint64 start = minter.saleOf(dr).start;
        uint64 end = minter.saleOf(dr).end;
        vm.warp(start);
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, end, 1);
        vm.warp(start + 1);
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, end, 1);
    }

    /// L465 `before = balanceOf`: a stray USDC donation to the minter must not brick mints
    /// (P15 compares to the balance before the funding step, not to zero).
    function test_T11_usdcDonationDoesNotBrickMint() public {
        usdcT.mint(address(minter), 1e6);
        _mint(drop, alice, 1);
        assertEq(usdcT.balanceOf(address(minter)), 1e6, "donation stays");
    }

    /// L465, the ETH path's own `before`.
    function test_T11_usdcDonationDoesNotBrickEthMint() public {
        usdcT.mint(address(minter), 1e6);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        minter.mintWithEth{value: REWARD + 0.5 ether}(drop, 1, alice, address(ethPool), _legs());
        assertEq(usdcT.balanceOf(address(minter)), 1e6, "donation stays");
    }

    // ------------------------------------------------------------------ T4: permit through the pass entry (L353)

    function test_T4_permitPassEntryUsesThePermit() public {
        DropController.DropParams memory p = _params();
        p.saleStart = uint64(block.timestamp + 100);
        vm.prank(creator);
        address dr = controller.createDrop(p);
        YolkoMinter.Sale memory s = minter.saleOf(dr);
        vm.prank(creator);
        minter.setGate(dr, signer, s.end, 2);
        vm.warp(s.start);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 pv, bytes32 pr_, bytes32 ps) = vm.sign(signerKey, minter.mintPassDigest(dr, alice, deadline));
        YolkoMinter.MintPass memory pass = YolkoMinter.MintPass(deadline, abi.encodePacked(pr_, ps, pv));
        YolkoMinter.Permit memory permit = _signPermit(alice, PRICE_USDC, deadline);
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        assertEq(usdcT.allowance(alice, address(minter)), 0, "no approve: only the permit");
        vm.prank(alice);
        YolkoMinter.Minted memory r = minter.mintWithUsdcPermitPass{value: REWARD}(dr, 1, alice, _legs(), permit, pass);
        assertEq(r.paid, PRICE_USDC);
    }

    function _signPermit(address owner, uint256 value, uint256 deadline)
        internal
        view
        returns (YolkoMinter.Permit memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                owner,
                address(minter),
                value,
                usdcT.nonces(owner),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(aliceKey, keccak256(abi.encodePacked("\x19\x01", usdcT.DOMAIN_SEPARATOR(), structHash)));
        return YolkoMinter.Permit(value, deadline, v, r, s);
    }

    // ------------------------------------------------------------------ T9: paths that touch nothing (L453, L526, L647)

    /// L453 `usdcIn != 0` / ROR `>= 0`: a free drop pulls no USDC (not even a zero transferFrom).
    function test_T9_freeDropPullsNoUsdc() public {
        address dr = _freeDrop();
        vm.deal(alice, 1 ether);
        vm.expectCall(address(usdcT), abi.encodeWithSelector(IERC20.transferFrom.selector), 0);
        vm.prank(alice);
        minter.mintWithUsdc{value: REWARD}(dr, 1, alice, YolkoMinter.Legs(new address[](0), new uint256[](0)));
    }

    /// L526 `deferred != 0`: no group fell back, so the Redeemer's allowance is not touched.
    function test_T9_noFallbackNoApprove() public {
        vm.expectCall(address(usdcT), abi.encodeWithSelector(IERC20.approve.selector, address(redeemer), 0), 0);
        _mint(drop, alice, 1);
    }

    /// L647 `fee != 0`: a fee-waived drop deposits nothing to ProtocolRewards.
    function test_T9_waivedDropDepositsNoFee() public {
        vm.prank(treasury);
        minter.setFeeWaiver(creator, true);
        DropController.DropParams memory p = _params();
        p.noMintFee = true;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        usdcT.mint(alice, PRICE_USDC);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        vm.expectCall(pr, abi.encodeWithSignature("deposit(address,bytes4,string)", treasury, bytes4(0), ""), 0);
        minter.mintWithUsdc{value: 0}(dr, 1, alice, _legs());
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ T10: exact ETH budget (L435, L469)

    /// L435 `owedWeth > _maxIn` and L469 `budget != r.paid`: a budget that is exactly what the
    /// swap owes is accepted and needs no refund, so a buyer that cannot receive ETH still mints.
    function test_T10_exactBudgetNoRefund() public {
        NoReceiveBuyer b = new NoReceiveBuyer();
        vm.deal(address(this), 1 ether);
        uint256 paid = b.buy{value: REWARD + _ethBudget()}(minter, drop, alice, address(ethPool), _legs());
        assertEq(paid, _ethBudget(), "spent the whole budget");
        assertEq(address(b).balance, 0);
    }

    // ------------------------------------------------------------------ T6: leg floors and gas (L534, L576, L497)

    /// L534 `minStockOutPerToken[j] * n`: the floor scales with the group's token count.
    function test_T6_minOutScalesWithGroupSize() public {
        address dr = _drop2();
        YolkoMinter.Legs memory l = _legs2();
        l.minStockOutPerToken[0] = MINT_STOCK + 1; // one token buys MINT_STOCK; two tokens buy 2 * MINT_STOCK
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 4, l); // 2 tokens per group
        assertEq(r.fallbackMask, 1, "group 0 misses 2 * (MINT_STOCK + 1) and falls back");
        assertEq(r.stockIn[0], 0);
        assertEq(r.stockIn[1], 2 * MINT_STOCK);
    }

    /// L576 `g0 - gasleft() >= LEG_OOG`: a leg that burns its whole LEG_GAS reverts the mint even
    /// when the transaction's own gas is small (so `g0 % gasleft()` would read small).
    function test_T6_legOutOfGasWithTightTxGas() public {
        ScriptedPool burner = _legPool();
        // a pool that burns all its gas: hook into an infinite loop
        BurnTarget bt = new BurnTarget();
        burner.setHook(address(bt), abi.encodeCall(BurnTarget.burn, ()), 0);
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.LegOutOfGas.selector, address(burner)));
        minter.mintWithUsdc{value: REWARD, gas: 3_300_000}(drop, 1, alice, _legsOf(address(burner)));
        vm.stopPrank();
    }

    /// L497 `usdcOut != -int256(usdcIn)`: a pool that reports more output than asked is a
    /// PartialFill too (exact-output means exactly).
    function test_T6_ethFundingOverDeliveryReverts() public {
        ScriptedPool ep = _scripted(address(wethT), address(usdcT), 60, true);
        ep.set(0, _ethBudget(), false, false, false);
        ep.setRetExtra(1);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PartialFill.selector, uint256(PRICE_USDC) + 1, PRICE_USDC));
        minter.mintWithEth{value: REWARD + 0.5 ether}(drop, 1, alice, address(ep), _legs());
    }

    // ------------------------------------------------------------------ T5: price limits (L565, L488)

    /// L565 `lim = CLMath.legLimit(...)`: the leg's swap carries a real price limit, never 0.
    function test_T5_legSwapGetsAPriceLimit() public {
        ScriptedPool lp = _legPool();
        lp.set(MINT_STOCK, 0, false, false, false);
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        YolkoMinter.Minted memory r = minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legsOf(address(lp)));
        vm.stopPrank();
        assertEq(r.fallbackMask, 0, "the scripted leg filled");
        assertGt(lp.lastLimit(), CLMath.MIN_SQRT_RATIO_PLUS_ONE - 1, "limit set");
        assertLt(lp.lastLimit(), CLMath.MAX_SQRT_RATIO_MINUS_ONE + 1, "limit in range");
    }

    /// L488 `wethIs0 ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE`: the ETH funding swap
    /// limit is on the side of its direction.
    function test_T5_ethSwapLimitFollowsDirection() public {
        ScriptedPool ep = _scripted(address(wethT), address(usdcT), 60, true);
        ep.set(0, _ethBudget(), false, false, false);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        minter.mintWithEth{value: REWARD + 0.5 ether}(drop, 1, alice, address(ep), _legs());
        bool wethIs0 = address(wethT) < address(usdcT);
        assertEq(ep.lastZfo(), wethIs0);
        assertEq(
            uint256(ep.lastLimit()),
            wethIs0 ? uint256(CLMath.MIN_SQRT_RATIO_PLUS_ONE) : uint256(CLMath.MAX_SQRT_RATIO_MINUS_ONE)
        );
    }

    // ------------------------------------------------------------------ T1: callback modes (P14)

    /// L418 `&&`: while a leg is in flight, a third address calling the callback is BadCallback.
    function test_T1_thirdPartyCallbackDuringLegIsBadCallback() public {
        ScriptedPool lp = _legPool();
        Poker pk = new Poker();
        lp.set(0, 0, true, false, false); // no callback of its own: the leg falls back
        lp.setHook(address(pk), abi.encodeCall(Poker.go, (address(minter))), 0);
        _mintWith(lp);
        assertEq(pk.err(), abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(pk)));
    }

    /// L419 (CR): the leg callback answers once; a second callback inside the same swap is BadCallback.
    function test_T1_secondLegCallbackIsBadCallback() public {
        ScriptedPool lp = _legPool();
        lp.set(MINT_STOCK, 0, false, true, false);
        _mintWith(lp);
        assertEq(lp.err2(), abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(lp)));
    }

    /// L433 (CR): same for the ETH funding swap's callback.
    function test_T1_secondEthCallbackIsBadCallback() public {
        ScriptedPool ep = _scripted(address(wethT), address(usdcT), 60, true);
        ep.set(0, _ethBudget(), false, true, false);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        minter.mintWithEth{value: REWARD + 0.5 ether}(drop, 1, alice, address(ep), _legs());
        assertEq(ep.err2(), abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(ep)));
    }

    /// L422 `d > 0 ? d : 0`, L424 `owed != want` (MIA, ROR `<`, `>`): the leg callback accepts
    /// exactly the USDC the leg asked for; anything else is PartialFill(owed, want) and the group
    /// falls back.
    function test_T1_legCallbackOwedMustEqualWant() public {
        int256 want = int256(uint256(PRICE_USDC));
        int256[4] memory deltas = [want - 1, want + 1, int256(0), int256(-5)];
        uint256[4] memory owedShown = [uint256(want - 1), uint256(want + 1), 0, 0];
        for (uint256 i; i < 4; i++) {
            ScriptedPool lp = _legPool();
            lp.set(0, 0, false, false, true); // pays nothing, keeps the callback's revert
            lp.setDelta(true, deltas[i]);
            YolkoMinter.Minted memory r = _mintWith(lp);
            assertEq(r.fallbackMask, 1, "group falls back");
            assertEq(lp.err1(), abi.encodeWithSelector(YolkoMinter.PartialFill.selector, owedShown[i], uint256(want)));
        }
    }

    /// L435 `owedWeth > _maxIn`: one wei over the budget is OverMaxIn (the exact budget passes: T10).
    function test_T1_ethOwedOverBudgetReverts() public {
        ScriptedPool ep = _scripted(address(wethT), address(usdcT), 60, true);
        ep.set(0, _ethBudget() + 1, false, false, false);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverMaxIn.selector, _ethBudget() + 1, _ethBudget()));
        minter.mintWithEth{value: REWARD + _ethBudget()}(drop, 1, alice, address(ep), _legs());
    }

    function _mintWith(ScriptedPool lp) internal returns (YolkoMinter.Minted memory r) {
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        r = minter.mintWithUsdc{value: REWARD}(drop, 1, alice, _legsOf(address(lp)));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ T2: state left behind (L495, L499, L578, L579)

    /// L579 `_legGot = 0`: the next group's pool answers without asking for its input; it must
    /// not inherit the previous leg's `got` (stock that never arrived).
    function test_T2_staleLegGotIsNotInherited() public {
        address dr = _drop2();
        ScriptedPool silent = _scripted(address(usdcT), address(stock2), 30, false);
        silent.set(0, 0, true, false, false); // returns without a callback, pays nothing
        stock2.mint(address(silent), 1e14);
        YolkoMinter.Legs memory l = _legs2();
        l.pools[1] = address(silent);
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 2, l);
        assertEq(r.fallbackMask, 2, "group 1 falls back");
        assertEq(r.stockIn[0], MINT_STOCK);
        assertEq(r.stockIn[1], 0, "no stock credited that never arrived");
    }

    // The leg and funding fields are `transient`: stale state is only visible inside one
    // transaction. The probes below run inside the mint's own transaction: the pool is the
    // minter's caller, so the ETH refund reaches it after the swap and it calls the callback then.

    /// L578 `_legPool = address(0)` after the swap: a pool that never called back is not left
    /// authorised for a later callback.
    function test_T2_legPoolClearedAfterSilentSwap() public {
        ScriptedPool silent = _legPool();
        silent.set(0, 0, true, false, false);
        silent.setProbe(address(minter), int256(uint256(PRICE_USDC)), -1);
        silent.forward{value: REWARD + 0.5 ether}(
            address(minter),
            abi.encodeCall(YolkoMinter.mintWithEth, (drop, 1, alice, address(ethPool), _legsOf(address(silent))))
        );
        assertEq(silent.err3(), abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(silent)));
    }

    /// L495 `_ethPool = address(0)` after the swap: a funding pool that pays out without asking
    /// for its input (a lying pool) is not left authorised for a later callback.
    function test_T2_ethPoolClearedAfterSilentSwap() public {
        ScriptedPool liar = _scripted(address(wethT), address(usdcT), 70, true);
        liar.set(0, 0, true, false, false);
        liar.setProbe(address(minter), int256(1), int256(-1));
        liar.forward{value: REWARD + 0.5 ether}(
            address(minter), abi.encodeCall(YolkoMinter.mintWithEth, (drop, 1, alice, address(liar), _legs()))
        );
        assertEq(liar.err3(), abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(liar)));
    }

    /// L499 `_paid = 0`: a second ETH mint in the same transaction, funded by a pool that pays
    /// without asking for its input, reports paid = 0, not the first mint's WETH.
    function test_T2_paidNotInheritedWithinATransaction() public {
        ScriptedPool liar = _scripted(address(wethT), address(usdcT), 70, true);
        liar.set(0, 0, true, false, false);
        TwiceBuyer tb = new TwiceBuyer();
        vm.deal(address(this), 2 ether);
        (uint256 paid1, uint256 paid2) =
            tb.go{value: 2 * (REWARD + 0.5 ether)}(minter, drop, alice, address(ethPool), address(liar), _legs());
        assertEq(paid1, _ethBudget());
        assertEq(paid2, 0, "paid is this swap's");
    }

    // ------------------------------------------------------------------ T3: reentrancy guards (L336, L378, L388, L401)

    function _reentrant() internal returns (ScriptedPool rp, address freeDrop) {
        freeDrop = _freeDrop();
        rp = _legPool();
        rp.set(0, 0, true, false, false); // no callback: the leg falls back, the hook runs inside the swap
        rp.setHook(
            address(minter),
            abi.encodeCall(
                YolkoMinter.mintWithUsdc,
                (freeDrop, 1, address(rp), YolkoMinter.Legs(new address[](0), new uint256[](0)))
            ),
            REWARD
        );
    }

    function _assertBlocked(ScriptedPool rp) internal view {
        assertFalse(rp.innerOk(), "nested mint ran");
        assertEq(bytes4(rp.innerErr()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
    }

    function test_T3_mintWithUsdcIsGuarded() public {
        (ScriptedPool rp,) = _reentrant();
        _mintWith(rp);
        _assertBlocked(rp);
    }

    function test_T3_mintWithUsdcPermitIsGuarded() public {
        (ScriptedPool rp,) = _reentrant();
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        minter.mintWithUsdcPermit{value: REWARD}(
            drop, 1, alice, _legsOf(address(rp)), YolkoMinter.Permit(0, 0, 0, bytes32(0), bytes32(0))
        );
        vm.stopPrank();
        _assertBlocked(rp);
    }

    function test_T3_mintWithEthIsGuarded() public {
        (ScriptedPool rp,) = _reentrant();
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        minter.mintWithEth{value: REWARD + 0.5 ether}(drop, 1, alice, address(ethPool), _legsOf(address(rp)));
        _assertBlocked(rp);
    }

    function test_T3_mintWithUsdcPassIsGuarded() public {
        (ScriptedPool rp,) = _reentrant();
        DropController.DropParams memory p = _params();
        p.saleStart = uint64(block.timestamp + 100);
        vm.prank(creator);
        address dr = controller.createDrop(p);
        YolkoMinter.Sale memory s = minter.saleOf(dr);
        vm.prank(creator);
        minter.setGate(dr, signer, s.end, 2);
        vm.warp(s.start);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 pv, bytes32 pr_, bytes32 ps) = vm.sign(signerKey, minter.mintPassDigest(dr, alice, deadline));
        YolkoMinter.MintPass memory pass = YolkoMinter.MintPass(deadline, abi.encodePacked(pr_, ps, pv));
        usdcT.mint(alice, PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), PRICE_USDC);
        minter.mintWithUsdcPass{value: REWARD}(dr, 1, alice, _legsOf(address(rp)), pass);
        vm.stopPrank();
        _assertBlocked(rp);
    }
}

contract BurnTarget {
    function burn() external pure {
        uint256 x;
        while (true) {
            x++;
        }
    }
}
