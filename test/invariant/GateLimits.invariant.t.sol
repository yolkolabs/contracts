// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Backed721Setup} from "../utils/Backed721Setup.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {DropController} from "../../src/DropController.sol";
import {MockUSDC} from "../utils/MockTokens.sol";

/// Waitlist GTM plan Faz 2 (K8): random walks of pass / plain / ETH-pass mints over a
/// moving clock across the gate window. Ghosts count what each recipient received
/// while the gate was open and in total; the invariants: never above the window limit
/// inside the window, never above the sale limit overall, and the ghost total equals
/// the contract's own counter.
contract GateHandler is Test {
    YolkoMinter immutable m;
    MockUSDC immutable usdc;
    address immutable drop;
    address immutable ethPool;
    address immutable stockPool;
    uint256 immutable signerKey;
    uint64 public immutable until;
    uint64 public immutable end;
    address[3] public holders;
    address immutable creator;
    address immutable signer;

    mapping(address => uint256) public windowMinted;
    mapping(address => uint256) public totalMinted;
    uint256 public gatedPlainAccepted; // must stay 0

    constructor(
        YolkoMinter m_,
        MockUSDC u_,
        address d_,
        address ep,
        address sp,
        uint256 key,
        uint64 until_,
        uint64 end_,
        address creator_
    ) {
        (m, usdc, drop, ethPool, stockPool, signerKey, until, end) = (m_, u_, d_, ep, sp, key, until_, end_);
        (creator, signer) = (creator_, vm.addr(key));
        prevUntil = until_;
        for (uint256 i; i < 3; i++) {
            holders[i] = makeAddr(string.concat("g", vm.toString(i)));
        }
        u_.approve(address(m_), type(uint256).max);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    /// The clock does not leave the gate window before one window mint landed: with steps up to
    /// 400 s the 1,900 s window used to close within ~8 warps, often after only one or two gated
    /// pass calls (q = 3 is always over the window limit of 2), and afterInvariant then failed on
    /// some seeds (measured 7/100). If gated mints never land, the walk stays in the window and
    /// "no public mint" fails instead, so the liveness proof keeps its teeth.
    function warp(uint256 dt) external {
        uint256 t = block.timestamp + bound(dt, 1, 400);
        if (windowOk == 0 && t >= until) t = until - 1;
        if (t >= end) t = end - 1;
        vm.warp(t);
    }

    function _pass(address to, uint256 deadline) internal view returns (YolkoMinter.MintPass memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, m.mintPassDigest(drop, to, deadline));
        return YolkoMinter.MintPass(deadline, abi.encodePacked(r, s, v));
    }

    /// D99 P8: the single-stock drop's one leg, no floor of its own.
    function _legs() internal view returns (YolkoMinter.Legs memory l) {
        l.pools = new address[](1);
        l.pools[0] = stockPool;
        l.minStockOutPerToken = new uint256[](1);
    }

    uint256 public windowOk;
    uint256 public publicOk;

    function _book(address to, uint256 q, bool gated) internal {
        totalMinted[to] += q;
        if (gated) windowMinted[to] += q;
        if (gated) windowOk++;
        else publicOk++;
    }

    function mintPass(uint256 seed, uint256 q) external {
        address to = holders[seed % 3];
        q = bound(q, 1, 3);
        uint256 price = uint256(m.saleOf(drop).priceUsdc) * q;
        usdc.mint(address(this), price);
        vm.deal(address(this), address(this).balance + m.MINT_FEE() * q);
        bool gated = block.timestamp < m.gateOf(drop).until;
        try m.mintWithUsdcPass{value: m.MINT_FEE() * q}(drop, q, to, _legs(), _pass(to, block.timestamp)) {
            _book(to, q, gated);
        } catch {}
    }

    function mintEthPass(uint256 seed, uint256 q) external {
        address to = holders[seed % 3];
        q = bound(q, 1, 3);
        uint256 v = m.MINT_FEE() * q + 1 ether;
        vm.deal(address(this), address(this).balance + v);
        bool gated = block.timestamp < m.gateOf(drop).until;
        try m.mintWithEthPass{value: v}(drop, q, to, ethPool, _legs(), _pass(to, block.timestamp)) {
            _book(to, q, gated);
        } catch {}
    }

    function mintPlain(uint256 seed, uint256 q) external {
        address to = holders[seed % 3];
        q = bound(q, 1, 3);
        uint256 price = uint256(m.saleOf(drop).priceUsdc) * q;
        usdc.mint(address(this), price);
        vm.deal(address(this), address(this).balance + m.MINT_FEE() * q);
        bool gated = block.timestamp < m.gateOf(drop).until;
        try m.mintWithUsdc{value: m.MINT_FEE() * q}(drop, q, to, _legs()) {
            if (gated) gatedPlainAccepted++;
            _book(to, q, gated);
        } catch {}
    }

    // F1.4 (S48 A-13, D-05): the creator closes the window early, or tries to re-open it.
    uint64 public prevUntil;
    uint256 public widened; // must stay 0: closeGate only narrows
    uint256 public reopened; // must stay 0: setGate is once
    uint256 public closes;

    function closeGate(uint256 seed) external {
        if (windowOk == 0 || seed % 4 != 0) return; // rare, and only after a window mint (liveness)
        vm.prank(creator);
        m.closeGate(drop);
        closes++;
        _track();
    }

    function setGateAgain(uint64 until_, uint32 maxPer) external {
        vm.prank(creator);
        try m.setGate(drop, signer, until_, maxPer) {
            reopened++;
        } catch {}
        _track();
    }

    function _track() internal {
        uint64 u = m.gateOf(drop).until;
        if (u > prevUntil) widened++;
        prevUntil = u;
    }

    receive() external payable {}
}

contract GateLimitsInvariantTest is Backed721Setup {
    GateHandler h;
    address gdrop;
    uint256 signerKey;
    uint64 constant T0 = 1_900_000_000;
    uint64 constant START = T0 + 100;
    uint64 constant UNTIL = T0 + 2_000;
    uint64 constant END = T0 + 20_000;

    function setUp() public {
        _setUpStack();
        (address signer, uint256 key) = makeAddrAndKey("gate-signer");
        signerKey = key;
        vm.warp(T0);
        DropController.DropParams memory p = _params();
        p.saleStart = START;
        p.duration = uint32(END - START);
        p.maxPerAddress = 5;
        vm.prank(creator);
        gdrop = controller.createDrop(p);
        deployer.verifyDrop(stack, gdrop);
        vm.prank(creator);
        minter.setGate(gdrop, signer, UNTIL, 2);
        vm.warp(START);
        h = new GateHandler(minter, usdcT, gdrop, address(ethPool), address(stockPool), key, UNTIL, END, creator);
        targetContract(address(h));
    }

    function invariant_windowAndTotalLimits() public view {
        for (uint256 i; i < 3; i++) {
            address a = h.holders(i);
            assertLe(h.windowMinted(a), 2, "window limit");
            assertLe(h.totalMinted(a), 5, "sale limit");
            assertEq(minter.mintedTo(gdrop, a), h.totalMinted(a), "one counter");
        }
        assertEq(h.gatedPlainAccepted(), 0, "no plain mint while gated");
    }

    // @matrix A-13 D-05
    function invariant_closeGateOnlyNarrows() public view {
        YolkoMinter.Gate memory g = minter.gateOf(gdrop);
        assertEq(h.widened(), 0, "the window never widens");
        assertEq(h.reopened(), 0, "setGate is once");
        assertLe(g.until, UNTIL);
        assertEq(g.signer, vm.addr(signerKey), "signer stays");
        assertEq(g.maxPerAddress, 2);
    }

    /// The walk must reach both phases, or the invariant proved nothing.
    function afterInvariant() public view {
        assertGt(h.windowOk(), 0, "no window mint");
        assertGt(h.publicOk(), 0, "no public mint");
    }
}
