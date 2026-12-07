// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {StockConverter} from "../../src/StockConverter.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DropController} from "../../src/DropController.sol";
import {CLPools} from "../../src/lib/CLPools.sol";
import {StockGroups} from "../../src/lib/StockGroups.sol";
import {ICLPool} from "../../src/interfaces/IStockSwap.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockCLPool, MockCLFactory, MockFeed} from "../utils/MockCL.sol";

/// A canonical-looking pool that runs scripted calls inside `swap`: optionally pays
/// `payOut` of `payToken` to the recipient first, then calls `target` with `data`
/// `times` times (a failing call bubbles), or burns all its gas (`burn`).
contract HookPool {
    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;
    address public target;
    bytes public data;
    uint8 public times;
    bool public burn;
    address public payToken;
    uint256 public payOut;

    constructor(address a, address b, int24 ts) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        tickSpacing = ts;
    }

    function setHook(address t, bytes calldata d, uint8 n) external {
        (target, data, times) = (t, d, n);
    }

    function setPay(address token, uint256 amount) external {
        (payToken, payOut) = (token, amount);
    }

    function setBurn(bool b) external {
        burn = b;
    }

    function swap(address recipient, bool, int256, uint160, bytes calldata) external returns (int256, int256) {
        if (burn) {
            uint256 x;
            while (true) {
                x++;
            }
        }
        if (payOut != 0) IERC20(payToken).transfer(recipient, payOut);
        for (uint256 i; i < times; i++) {
            (bool ok, bytes memory ret) = target.call(data);
            if (!ok) {
                assembly {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
        return (0, 0);
    }
}

/// Initializable fixed-price pool for clone factories (P29: CREATE2-derived address).
contract CloneFactory {
    address public immutable poolImplementation;

    constructor() {
        poolImplementation = address(new HookPool(address(1), address(2), 1));
    }

    function create(address a, address b, int24 ts) external returns (address p) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        p = Clones.cloneDeterministic(poolImplementation, keccak256(abi.encode(t0, t1, ts)));
    }

    function getPool(address, address, int24) external pure returns (address) {
        return address(0);
    }
}

contract CheckHarness {
    function check(address pool, address a, address b, address f1, address i1, address f2, address i2)
        external
        view
    {
        CLPools.check(pool, a, b, f1, i1, f2, i2);
    }
}

/// A clone of HookPool reads tickSpacing from the impl's immutables (1): the CREATE2 check
/// recomputes with ts = 1, so a clone made for ts = 1 matches.
/// D99 multi-stock (plan (internal doc), F1.1).
contract MultiStockTest is Backed721Setup {
    uint256 constant K_MAX = 16;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address[] stocks; // stocks[0] = `stock`; all allowlisted, one canonical pool each (cl1, ts 10)
    mapping(address => address) poolOf;

    function setUp() public {
        _setUpStack();
        stocks.push(address(stock));
        poolOf[address(stock)] = address(stockPool);
        for (uint256 i = 1; i < K_MAX; i++) {
            MockB20 s = new MockB20();
            registry.setStock(address(s), _stockConfig());
            MockCLPool p = new MockCLPool(address(usdcT), address(s), 10, 1e8, uint256(STOCK_PRICE) / 100);
            cl1.register(p);
            s.mint(address(p), 1e14);
            stocks.push(address(s));
            poolOf[address(s)] = address(p);
        }
    }

    // ------------------------------------------------------------------ helpers

    function _firstK(uint256 k) internal view returns (address[] memory xs) {
        xs = new address[](k);
        for (uint256 i; i < k; i++) {
            xs[i] = stocks[i];
        }
    }

    function _dropK(uint256 k, uint64 supply, uint128 price) internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.stocks = _firstK(k);
        p.editionSize = supply;
        p.priceUsdc = price;
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    function _legsK(uint256 k) internal view returns (YolkoMinter.Legs memory l) {
        l.pools = new address[](k);
        l.minStockOutPerToken = new uint256[](k);
        for (uint256 j; j < k; j++) {
            l.pools[j] = poolOf[stocks[j]];
        }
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

    function _mintEth(address dr, address to, uint256 q, YolkoMinter.Legs memory l, uint256 budget)
        internal
        returns (YolkoMinter.Minted memory r)
    {
        vm.deal(to, to.balance + REWARD * q + budget);
        vm.prank(to);
        r = minter.mintWithEth{value: REWARD * q + budget}(dr, q, to, address(ethPool), l);
    }

    function _stockOf(address dr, uint256 id) internal view returns (address s) {
        (s,) = redeemer.backingOf(dr, id);
    }

    function _breakPool(address pool) internal {
        vm.mockCallRevert(pool, abi.encodeWithSelector(ICLPool.swap.selector), "pool down");
    }

    uint256 constant BACKING_EACH_USDC = uint256(PRICE_USDC) * BACKING_BPS / 10_000;

    /// Every stock: booked == wallet balance == Σ its ledger rows (single holder list).
    function _assertBooks(address dr, uint256 k, uint256 maxId, address[] memory holders) internal view {
        address w = redeemer.walletOf(creator);
        for (uint256 j; j < k; j++) {
            address s = stocks[j];
            uint256 bal = IERC20(s).balanceOf(w);
            assertEq(redeemer.booked(creator, s), bal, "booked == wallet");
            assertEq(_dropStockRows(dr, s, maxId, holders), bal, "rows == wallet");
        }
    }

    // ------------------------------------------------------------------ happy path

    function _happyUsdc(uint256 k) internal {
        address dr = _dropK(k, 1000, PRICE_USDC);
        assertEq(redeemer.stocksOf(dr).length, k);
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 10, _legsK(k));
        assertEq(r.firstTokenId, 1);
        assertEq(r.fallbackMask, 0);
        assertEq(r.paid, 10 * uint256(PRICE_USDC));
        assertEq(r.stockIn.length, k);
        for (uint256 j; j < k; j++) {
            uint256 n = StockGroups.count(1, 10, k, j);
            assertEq(r.stockIn[j], n * MINT_STOCK, "group stock");
            assertEq(redeemer.mintBackingOutstanding(dr, stocks[j]), n * MINT_NET, "outstanding per stock");
            assertEq(redeemer.creatorStock(dr, stocks[j]), n * MINT_CREATOR, "creator per stock");
        }
        for (uint256 id = 1; id <= 10; id++) {
            assertEq(_stockOf(dr, id), stocks[(id - 1) % k], "token stock");
            assertEq(redeemer.mintStockOf(dr, id), MINT_NET);
        }
        assertEq(usdcT.balanceOf(address(minter)), 0, "P15");
        assertEq(usdcT.allowance(address(minter), address(redeemer)), 0);
        _assertBooks(dr, k, 10, new address[](0));
    }

    function test_D99_happy_usdc_k8() public whenBuilt {
        _happyUsdc(8);
    }

    function test_D99_happy_usdc_k16() public whenBuilt {
        _happyUsdc(16);
    }

    function test_D99_happy_eth_k8_oneFundingSwap() public whenBuilt {
        address dr = _dropK(8, 1000, PRICE_USDC);
        uint256 budget = 1 ether;
        uint256 b0 = alice.balance;
        vm.recordLogs();
        YolkoMinter.Minted memory r = _mintEth(dr, alice, 10, _legsK(8), budget);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(r.fallbackMask, 0);
        // 750 USDC at 3000 USDC/ETH = 0.25 ETH (mock pool rounds up)
        assertApproxEqAbs(r.paid, 0.25 ether, 1);
        assertEq(alice.balance, b0 + REWARD * 10 + budget - REWARD * 10 - r.paid, "refund");
        uint256 credited;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == Redeemer.MintCredited.selector) credited++;
        }
        assertEq(credited, 8, "P17: one MintCredited per group");
        assertEq(usdcT.balanceOf(address(minter)), 0, "P15");
        assertEq(wethT.balanceOf(address(minter)), 0);
        assertEq(address(minter).balance, 0);
        _assertBooks(dr, 8, 10, new address[](0));
    }

    function test_D99_redeemEachStock_claim_withdraw() public whenBuilt {
        uint256 k = 8;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _mintUsdc(dr, alice, 10, _legsK(k));
        // stock 2 blocks alice: her redeem of token 3 defers to claimableStock for that stock only
        MockB20(stocks[2]).setBlocked(alice, true);
        for (uint256 id = 1; id <= k; id++) {
            vm.prank(alice);
            I721(dr).safeTransferFrom(alice, address(redeemer), id);
            address s = stocks[id - 1];
            if (id == 3) {
                assertEq(redeemer.claimableStock(dr, s, alice), MINT_NET, "deferred");
                assertEq(IERC20(s).balanceOf(alice), 0);
            } else {
                assertEq(IERC20(s).balanceOf(alice), MINT_NET, "redeem pays the token's stock");
            }
        }
        address[] memory hs = new address[](1);
        hs[0] = alice;
        _assertBooks(dr, k, 10, hs);
        MockB20(stocks[2]).setBlocked(alice, false);
        vm.prank(alice);
        assertEq(redeemer.withdrawStock(dr, stocks[2]), MINT_NET);
        assertEq(IERC20(stocks[2]).balanceOf(alice), MINT_NET);
        // claim: stock 5 blocks the creator -> only that stock is deferred
        MockB20(stocks[5]).setBlocked(creator, true);
        uint256 owed5 = redeemer.creatorStock(dr, stocks[5]);
        vm.recordLogs();
        _claimAll(creator);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 claimed;
        uint256 deferred;
        for (uint256 i; i < logs.length; i++) {
            bytes32 t = logs[i].topics[0];
            if (t == Redeemer.StockClaimed.selector) claimed++;
            if (t == Redeemer.StockClaimDeferred.selector) {
                deferred++;
                assertEq(address(uint160(uint256(logs[i].topics[2]))), stocks[5]);
                assertEq(abi.decode(logs[i].data, (uint256)), owed5);
            }
        }
        assertEq(claimed, k - 1);
        assertEq(deferred, 1);
        for (uint256 j; j < k; j++) {
            if (j == 5) assertGt(redeemer.creatorStock(dr, stocks[j]), 0);
            else assertEq(redeemer.creatorStock(dr, stocks[j]), 0);
        }
        _assertBooks(dr, k, 10, hs);
    }

    function test_D99_topUp_explicitStock() public whenBuilt {
        uint256 k = 8;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _mintUsdc(dr, alice, 10, _legsK(k));
        MockB20 s1 = MockB20(stocks[1]);
        s1.mint(feeSink, 1e10);
        vm.startPrank(feeSink);
        s1.approve(address(redeemer), type(uint256).max);
        uint256[] memory ids = new uint256[](2);
        uint256[] memory amts = new uint256[](2);
        (ids[0], ids[1], amts[0], amts[1]) = (2, 10, 7, 9); // ids 2 and 10 hold stocks[1] (k = 8)
        redeemer.topUp(dr, address(s1), ids, amts);
        assertEq(redeemer.topUpStockOf(dr, 2), 7);
        assertEq(redeemer.topUpStockOf(dr, 10), 9);
        ids[1] = 3; // holds stocks[2]
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUp(dr, address(s1), ids, amts);
        // range 1..10 of stocks[1]: ids 2 and 10 only; stocks[7]: id 8 only
        vm.recordLogs();
        redeemer.topUpRange(dr, address(s1), 1, 10, 5);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(redeemer.topUpStockOf(dr, 2), 12);
        assertEq(redeemer.topUpStockOf(dr, 10), 14);
        assertEq(redeemer.topUpStockOf(dr, 3), 0);
        bytes32 batch = Redeemer.TopUpBatch.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != batch) continue;
            (uint256 total, uint256 count, uint256 skipped) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            assertEq(total, 10);
            assertEq(count, 2);
            assertEq(skipped, 0);
        }
        // a stock not in the drop
        vm.expectRevert(Redeemer.BadTopUp.selector);
        redeemer.topUpRange(dr, stocks[9], 1, 10, 5);
        vm.stopPrank();
        _assertBooks(dr, k, 10, new address[](0));
    }

    function test_D99_topUpRange_skippedCountsVisitedIds() public whenBuilt {
        uint256 k = 4;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _mintUsdc(dr, alice, 9, _legsK(k));
        vm.prank(alice);
        I721(dr).safeTransferFrom(alice, address(redeemer), 5); // stocks[0]: ids 1, 5, 9
        MockB20 s0 = MockB20(stocks[0]);
        s0.mint(feeSink, 1e10);
        vm.startPrank(feeSink);
        s0.approve(address(redeemer), type(uint256).max);
        vm.recordLogs();
        redeemer.topUpRange(dr, address(s0), 1, 9, 3);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != Redeemer.TopUpBatch.selector) continue;
            (uint256 total, uint256 count, uint256 skipped) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            assertEq(total, 6);
            assertEq(count, 2);
            assertEq(skipped, 1, "id 5 (redeemed) visited and skipped");
        }
    }

    // ------------------------------------------------------------------ fallback (P12/P13)

    function test_P12_poolRevert_groupFallsBack() public whenBuilt {
        uint256 k = 8;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _breakPool(poolOf[stocks[3]]);
        uint256 accrued0 = redeemer.accruedUsdc(dr);
        uint256 n3 = StockGroups.count(1, 10, k, 3); // id 4
        vm.recordLogs();
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 10, _legsK(k));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != Redeemer.MintBackingDeferred.selector) continue;
            seen++;
            assertEq(address(uint160(uint256(logs[i].topics[2]))), stocks[3]);
            (uint256 idx, uint256 n, uint256 u, uint256 each) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
            assertEq(idx, 3);
            assertEq(n, n3);
            assertEq(u, n3 * uint256(PRICE_USDC));
            assertEq(each, BACKING_EACH_USDC);
        }
        assertEq(seen, 1, "P17: one MintBackingDeferred");
        assertEq(r.fallbackMask, 1 << 3);
        assertEq(r.stockIn[3], 0);
        for (uint256 id = 1; id <= 10; id++) {
            if ((id - 1) % k == 3) {
                assertEq(redeemer.mintStockOf(dr, id), 0);
                assertEq(redeemer.pendingUsdc(dr, id), BACKING_EACH_USDC);
                assertEq(usdcT.balanceOf(redeemer.payeeOf(dr, id)), BACKING_EACH_USDC, "on the payee");
                assertEq(redeemer.payeeOf(dr, id).code.length, 0, "payee not deployed (Internal 8)");
            } else {
                assertEq(redeemer.mintStockOf(dr, id), MINT_NET);
            }
        }
        assertEq(redeemer.accruedUsdc(dr) - accrued0, n3 * (uint256(PRICE_USDC) - BACKING_EACH_USDC));
        assertEq(redeemer.mintBackingOutstanding(dr, stocks[3]), 0);
        assertEq(usdcT.balanceOf(address(minter)), 0, "P15");
        assertEq(usdcT.allowance(address(minter), address(redeemer)), 0);
        _assertBooks(dr, k, 10, new address[](0));
    }

    function test_P12_belowMin_groupFallsBack() public whenBuilt {
        uint256 k = 4;
        address dr = _dropK(k, 1000, PRICE_USDC);
        YolkoMinter.Legs memory l = _legsK(k);
        l.minStockOutPerToken[1] = MINT_STOCK + 1;
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 4, l);
        assertEq(r.fallbackMask, 1 << 1);
        assertEq(redeemer.pendingUsdc(dr, 2), BACKING_EACH_USDC);
        assertEq(redeemer.mintStockOf(dr, 1), MINT_NET);
    }

    function test_P12_partialFill_groupFallsBack() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        MockCLPool(poolOf[stocks[0]]).setOutCap(1); // owed != exact input: PartialFill in the callback
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 2, _legsK(k));
        assertEq(r.fallbackMask, 1);
        assertEq(redeemer.pendingUsdc(dr, 1), BACKING_EACH_USDC);
        assertEq(redeemer.mintStockOf(dr, 2), MINT_NET, "next group starts clean");
    }

    /// P27: min 0 but the pool pays fewer stock units than tokens: the group falls back
    /// instead of reverting the whole mint with R-10 BadPrice.
    function test_P27_gotBelowN_fallsBack_noBadPrice() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        // a canonical pool (ts 200) that pays ~0 stock per USDC
        MockCLPool dust = new MockCLPool(address(usdcT), stocks[1], 200, 1, 1e12);
        cl1.register(dust);
        MockB20(stocks[1]).mint(address(dust), 1e14);
        YolkoMinter.Legs memory l = _legsK(k);
        l.pools[1] = address(dust);
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 4, l);
        assertEq(r.fallbackMask, 1 << 1);
        assertEq(redeemer.pendingUsdc(dr, 2), BACKING_EACH_USDC);
        assertEq(redeemer.pendingUsdc(dr, 4), BACKING_EACH_USDC);
    }

    function test_P12_allGroupsFallBack_noBook() public whenBuilt {
        uint256 k = 3;
        address dr = _dropK(k, 1000, PRICE_USDC);
        for (uint256 j; j < k; j++) {
            _breakPool(poolOf[stocks[j]]);
        }
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 5, _legsK(k));
        assertEq(r.fallbackMask, 7);
        for (uint256 j; j < k; j++) {
            assertEq(redeemer.booked(creator, stocks[j]), 0);
        }
        assertEq(I721(dr).ownerOf(5), alice);
        assertEq(usdcT.balanceOf(address(minter)), 0);
    }

    function test_P12_nonCanonicalPool_revertsWholeMint() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        MockCLPool rogue = new MockCLPool(address(usdcT), stocks[1], 10, 1e8, 150e6);
        YolkoMinter.Legs memory l = _legsK(k);
        l.pools[1] = address(rogue);
        usdcT.mint(alice, 2 * uint256(PRICE_USDC));
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(CLPools.PoolNotCanonical.selector, address(rogue)));
        minter.mintWithUsdc{value: 2 * REWARD}(dr, 2, alice, l);
        vm.stopPrank();
    }

    function test_P26_insufficientGasForLeg_reverts() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        YolkoMinter.Legs memory l = _legsK(k);
        usdcT.mint(alice, 2 * uint256(PRICE_USDC));
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectPartialRevert(YolkoMinter.InsufficientGasForLeg.selector);
        minter.mintWithUsdc{value: 2 * REWARD, gas: 600_000}(dr, 2, alice, l);
        vm.stopPrank();
    }

    function test_P26_legOutOfGas_revertsNoFallback() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        HookPool burner = new HookPool(address(usdcT), stocks[1], 300);
        burner.setBurn(true);
        cl1.register(MockCLPool(address(burner)));
        YolkoMinter.Legs memory l = _legsK(k);
        l.pools[1] = address(burner);
        usdcT.mint(alice, 2 * uint256(PRICE_USDC));
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.LegOutOfGas.selector, address(burner)));
        minter.mintWithUsdc{value: 2 * REWARD}(dr, 2, alice, l);
        vm.stopPrank();
    }

    /// P28: groups the mint does not touch may carry empty entries.
    function test_P28_untouchedEntriesNotRead() public whenBuilt {
        uint256 k = 8;
        address dr = _dropK(k, 1000, PRICE_USDC);
        YolkoMinter.Legs memory l = _legsK(k);
        for (uint256 j = 3; j < k; j++) {
            l.pools[j] = address(0);
        }
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 3, l);
        assertEq(r.fallbackMask, 0);
        // next mint starts at id 4: groups 3..7 touched, 0..2 not
        l = _legsK(k);
        l.pools[0] = address(0);
        l.pools[1] = address(0);
        l.pools[2] = address(0);
        r = _mintUsdc(dr, bob, 5, l);
        assertEq(r.firstTokenId, 4);
        assertEq(r.fallbackMask, 0);
    }

    function test_P8_badArrays() public whenBuilt {
        address dr = _dropK(4, 1000, PRICE_USDC);
        YolkoMinter.Legs memory l = _legsK(3);
        usdcT.mint(alice, uint256(PRICE_USDC));
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(YolkoMinter.BadArrays.selector);
        minter.mintWithUsdc{value: REWARD}(dr, 1, alice, l);
        vm.stopPrank();
    }

    /// The per-stock floors follow the stock, not the position in the mint: a second mint
    /// starting mid-cycle applies floor j to stock j.
    function test_P8_shiftedFirst_floorsFollowStock() public whenBuilt {
        uint256 k = 4;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _mintUsdc(dr, alice, 3, _legsK(k)); // ids 1..3
        // stock 3 now pays half: its floor is half, every other floor is the full amount
        MockCLPool p3 = MockCLPool(poolOf[stocks[3]]);
        if (p3.token0() == address(usdcT)) p3.setPrice(1e8, 2 * uint256(STOCK_PRICE) / 100);
        else p3.setPrice(2 * uint256(STOCK_PRICE) / 100, 1e8);
        // P35: stock 3's own feed doubled with its pool (else its group falls back)
        YolkoRegistry.StockConfig memory c = _stockConfig();
        c.feed = address(new MockFeed(8, 2 * STOCK_PRICE));
        registry.setStock(stocks[3], c);
        YolkoMinter.Legs memory l = _legsK(k);
        for (uint256 j; j < k; j++) {
            l.minStockOutPerToken[j] = j == 3 ? MINT_STOCK / 2 : MINT_STOCK;
        }
        YolkoMinter.Minted memory r = _mintUsdc(dr, bob, 4, l); // ids 4..7 -> stocks 3, 0, 1, 2
        assertEq(r.fallbackMask, 0, "a floor applied to the wrong stock would fall back");
        assertEq(redeemer.mintStockOf(dr, 4), uint256(MINT_STOCK / 2) * BACKING_BPS / 10_000);
        assertEq(redeemer.mintStockOf(dr, 5), MINT_NET);
    }

    // ------------------------------------------------------------------ P15 balance delta

    function test_P15_donationDoesNotBlockMints() public whenBuilt {
        address dr = _dropK(2, 1000, PRICE_USDC);
        usdcT.mint(address(minter), 1);
        _mintUsdc(dr, alice, 3, _legsK(2));
        assertEq(usdcT.balanceOf(address(minter)), 1, "the donation stays, nothing else");
        _breakPool(poolOf[stocks[0]]);
        _mintUsdc(dr, alice, 3, _legsK(2));
        assertEq(usdcT.balanceOf(address(minter)), 1);
    }

    // ------------------------------------------------------------------ callback state machine (P14, P31)

    function test_P31_externalCallback_badCallback() public whenBuilt {
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(this)));
        minter.uniswapV3SwapCallback(1, 1, "");
    }

    /// A leg pool that calls back twice: the second call is BadCallback, the leg reverts
    /// (its stock and payment undone) and the group falls back.
    function test_P31_nestedCallback_fallsBack() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        HookPool hp = new HookPool(address(usdcT), stocks[1], 300);
        cl1.register(MockCLPool(address(hp)));
        MockB20(stocks[1]).mint(address(hp), 1e10);
        hp.setPay(stocks[1], MINT_STOCK);
        (int256 a0, int256 a1) = address(usdcT) < stocks[1]
            ? (int256(uint256(PRICE_USDC)), int256(0))
            : (int256(0), int256(uint256(PRICE_USDC)));
        hp.setHook(address(minter), abi.encodeCall(YolkoMinter.uniswapV3SwapCallback, (a0, a1, "")), 2);
        YolkoMinter.Legs memory l = _legsK(k);
        l.pools[1] = address(hp);
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 2, l);
        assertEq(r.fallbackMask, 1 << 1);
        assertEq(usdcT.balanceOf(address(hp)), 0, "no payment survives");
        assertEq(redeemer.pendingUsdc(dr, 2), BACKING_EACH_USDC);
        // control: one callback is a valid leg
        hp.setHook(address(minter), abi.encodeCall(YolkoMinter.uniswapV3SwapCallback, (a0, a1, "")), 1);
        r = _mintUsdc(dr, alice, 2, l); // ids 3, 4 -> stocks 0, 1
        assertEq(r.fallbackMask, 0);
        assertEq(r.stockIn[1], MINT_STOCK);
        assertEq(usdcT.balanceOf(address(hp)), PRICE_USDC);
    }

    /// While group j's leg runs, a callback from any other pool is BadCallback: the leg
    /// reverts and falls back.
    function test_P31_callbackFromOtherPoolDuringLeg_fallsBack() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        HookPool other = new HookPool(address(wethT), address(usdcT), 50);
        other.setHook(address(minter), abi.encodeCall(YolkoMinter.uniswapV3SwapCallback, (int256(1), int256(1), "")), 1);
        HookPool hp = new HookPool(address(usdcT), stocks[0], 300);
        cl1.register(MockCLPool(address(hp)));
        MockB20(stocks[0]).mint(address(hp), 1e10);
        hp.setPay(stocks[0], MINT_STOCK);
        (int256 a0, int256 a1) = address(usdcT) < stocks[0]
            ? (int256(uint256(PRICE_USDC)), int256(0))
            : (int256(0), int256(uint256(PRICE_USDC)));
        YolkoMinter.Legs memory l = _legsK(k);
        l.pools[0] = address(hp);
        // control: hp's own callback is a valid leg
        hp.setHook(address(minter), abi.encodeCall(YolkoMinter.uniswapV3SwapCallback, (a0, a1, "")), 1);
        YolkoMinter.Minted memory r = _mintUsdc(dr, alice, 2, l);
        assertEq(r.fallbackMask, 0);
        // the same leg, but another pool calls back first
        hp.setHook(address(other), abi.encodeCall(HookPool.swap, (address(0), true, int256(0), uint160(0), "")), 1);
        r = _mintUsdc(dr, alice, 2, l);
        assertEq(r.fallbackMask, 1);
        assertEq(r.stockIn[1], MINT_STOCK, "the next group is unaffected");
    }

    /// During the ETH funding swap only the ETH pool may call back: a stock-pool callback
    /// reverts the whole mint (funding is not a fallback leg).
    function test_P14_stockCallbackDuringFunding_reverts() public whenBuilt {
        address dr = _dropK(2, 1000, PRICE_USDC);
        HookPool stockHook = new HookPool(address(usdcT), stocks[0], 300);
        stockHook.setHook(
            address(minter), abi.encodeCall(YolkoMinter.uniswapV3SwapCallback, (int256(1), int256(1), "")), 1
        );
        HookPool evilEth = new HookPool(address(wethT), address(usdcT), 100);
        cl2.register(MockCLPool(address(evilEth)));
        evilEth.setHook(address(stockHook), abi.encodeCall(HookPool.swap, (address(0), true, int256(0), uint160(0), "")), 1);
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BadCallback.selector, address(stockHook)));
        minter.mintWithEth{value: 2 * REWARD + 1 ether}(dr, 2, alice, address(evilEth), _legsK(2));
    }

    // ------------------------------------------------------------------ Internal 8: fallback token close / convert

    function test_Internal8_fallbackToken_redeemPaysUsdc_noRoyaltyEver() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _breakPool(poolOf[stocks[1]]);
        _mintUsdc(dr, alice, 2, _legsK(k));
        vm.clearMockedCalls();
        address p = redeemer.payeeOf(dr, 2);
        assertEq(p.code.length, 0);
        uint256 u0 = usdcT.balanceOf(alice);
        vm.prank(alice);
        I721(dr).safeTransferFrom(alice, address(redeemer), 2);
        assertEq(usdcT.balanceOf(alice) - u0, BACKING_EACH_USDC, "holder gets the pending USDC");
        assertEq(redeemer.pendingUsdc(dr, 2), 0);
        assertEq(usdcT.balanceOf(p), 0);
    }

    function test_Internal8_fallbackToken_harvestAndConvert() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _breakPool(poolOf[stocks[1]]);
        _mintUsdc(dr, alice, 2, _legsK(k));
        vm.clearMockedCalls();
        Redeemer.Route memory rt = Redeemer.Route(address(ethPool), poolOf[stocks[1]], 0);
        uint256 out = redeemer.harvestAndConvert(dr, 2, rt);
        assertGt(out, 0);
        assertEq(redeemer.royaltyStock(dr, 2), out);
        assertEq(redeemer.pendingUsdc(dr, 2), 0);
        assertEq(redeemer.booked(creator, stocks[1]), IERC20(stocks[1]).balanceOf(redeemer.walletOf(creator)));
        address cv = redeemer.converter();
        assertEq(usdcT.balanceOf(cv), 0, "converter keeps nothing");
        assertEq(wethT.balanceOf(cv), 0);
        assertEq(cv.balance, 0);
        (address s, uint256 amt) = redeemer.backingOf(dr, 2);
        assertEq(s, stocks[1]);
        assertEq(amt, out);
    }

    // ------------------------------------------------------------------ StockConverter (P24)

    function test_P24_converter_onlyRedeemer() public whenBuilt {
        StockConverter cv = StockConverter(redeemer.converter());
        assertEq(cv.redeemer(), address(redeemer));
        vm.expectRevert(abi.encodeWithSelector(StockConverter.NotRedeemer.selector, address(this)));
        cv.convert(address(stock), 1, address(this), address(ethPool), address(stockPool), 0);
    }

    /// The Redeemer books what reached the wallet, not what the converter says.
    function test_P24_converterReturnValueNotTrusted() public whenBuilt {
        uint256 k = 2;
        address dr = _dropK(k, 1000, PRICE_USDC);
        _breakPool(poolOf[stocks[1]]);
        _mintUsdc(dr, alice, 2, _legsK(k));
        vm.clearMockedCalls();
        vm.mockCall(redeemer.converter(), abi.encodeWithSelector(StockConverter.convert.selector), abi.encode(1e18));
        Redeemer.Route memory rt = Redeemer.Route(address(ethPool), poolOf[stocks[1]], 0);
        redeemer.harvestAndConvert(dr, 2, rt);
        assertEq(redeemer.royaltyStock(dr, 2), 0, "nothing arrived, nothing booked");
        assertEq(redeemer.pendingUsdc(dr, 2), BACKING_EACH_USDC, "the backing stays pending");
    }

    // ------------------------------------------------------------------ P29 pool check

    function test_P29_create2Path_and_getPoolFallback() public {
        CheckHarness h = new CheckHarness();
        CloneFactory cf = new CloneFactory();
        address a = address(usdcT);
        address b = address(stock);
        address clone = cf.create(a, b, 1); // the impl's tickSpacing() is 1
        address impl = cf.poolImplementation();
        MockCLFactory empty = new MockCLFactory();
        // CREATE2 match: getPool (0 on both factories) is never needed
        h.check(clone, a, b, address(cf), impl, address(empty), address(0));
        h.check(clone, b, a, address(empty), address(0), address(cf), impl);
        // no impl known: getPool fallback (stockPool is registered in cl1)
        h.check(address(stockPool), a, b, address(cl1), address(0), address(cl2), address(0));
        // neither
        vm.expectRevert(abi.encodeWithSelector(CLPools.PoolNotCanonical.selector, clone));
        h.check(clone, a, b, address(empty), address(0), address(empty), address(0));
        // a wrong impl falls back to getPool, which knows the pool
        h.check(address(stockPool), a, b, address(cl1), impl, address(cl2), impl);
    }

    // ------------------------------------------------------------------ create validation

    function _create(address[] memory st, uint64 supply) internal {
        DropController.DropParams memory p = _params();
        p.stocks = st;
        p.editionSize = supply;
        vm.prank(creator);
        controller.createDrop(p);
    }

    function test_D99_createBounds() public whenBuilt {
        vm.expectRevert(DropController.BadStocks.selector);
        _create(new address[](0), 10);
        address[] memory s17 = new address[](17);
        for (uint256 i; i < 16; i++) {
            s17[i] = stocks[i];
        }
        s17[16] = makeAddr("x");
        vm.expectRevert(DropController.BadStocks.selector);
        _create(s17, 100);
        vm.expectRevert(DropController.BadStocks.selector);
        _create(_firstK(4), 3); // k > editionSize
        address[] memory dup = _firstK(3);
        dup[2] = dup[0];
        vm.expectRevert(DropController.BadStocks.selector);
        _create(dup, 10);
        address[] memory bad = _firstK(3);
        bad[1] = makeAddr("not-allowlisted");
        vm.expectRevert(abi.encodeWithSelector(Redeemer.StockNotAllowed.selector, bad[1]));
        _create(bad, 10);
        _create(_firstK(16), 16); // k == editionSize == MAX_STOCKS
    }

    function test_D94_freeDrop_k16_emptyArrays() public whenBuilt {
        address dr = _dropK(16, 1000, 0);
        YolkoMinter.Legs memory none;
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        YolkoMinter.Minted memory r = minter.mintWithUsdc{value: 20 * REWARD}(dr, 20, alice, none);
        assertEq(r.firstTokenId, 1);
        assertEq(r.stockIn.length, 0);
        for (uint256 id = 1; id <= 20; id++) {
            (address s, uint256 amt) = redeemer.backingOf(dr, id);
            assertEq(s, stocks[(id - 1) % 16]);
            assertEq(amt, 0);
        }
    }

    // ------------------------------------------------------------------ F2.2 fuzz

    /// k in 1..16, qty in 1..40, `first` shifted by an earlier mint, a random set of pools
    /// down (P12), USDC or ETH. Every token holds stocks[(id-1) % k] and is backed either by
    /// mint stock or by pending USDC; the fallback mask is exactly the touched down groups;
    /// books, P13 accrual and P15 hold. Group sizes themselves rest on the full sweep (P34a).
    function testFuzz_D99_groupsAndFallback(uint8 kSeed, uint8 qSeed, uint8 preSeed, uint16 mask, bool viaEth)
        public
        whenBuilt
    {
        uint256 k = bound(kSeed, 1, 16);
        uint256 q = bound(qSeed, 1, 40);
        uint256 pre = bound(preSeed, 0, 20);
        address dr = _dropK(k, 1000, PRICE_USDC);
        if (pre != 0) _mintUsdc(dr, bob, pre, _legsK(k));
        uint256 first = pre + 1;
        uint256 down = uint256(mask) & ((1 << k) - 1);
        for (uint256 j; j < k; j++) {
            if (down & (1 << j) != 0) MockCLPool(poolOf[stocks[j]]).setDown(true);
        }
        uint256 acc0 = redeemer.accruedUsdc(dr);
        YolkoMinter.Minted memory r =
            viaEth ? _mintEth(dr, alice, q, _legsK(k), 10 ether) : _mintUsdc(dr, alice, q, _legsK(k));
        assertEq(r.firstTokenId, first, "first");

        uint256 want;
        uint256 deferredTokens;
        for (uint256 j; j < k; j++) {
            uint256 n = StockGroups.count(first, q, k, j);
            if (n == 0) {
                assertEq(r.stockIn[j], 0, "untouched group swapped nothing");
                continue;
            }
            if (down & (1 << j) != 0) {
                want |= 1 << j;
                deferredTokens += n;
                assertEq(r.stockIn[j], 0, "fallback group swapped nothing");
            } else {
                assertEq(r.stockIn[j], n * MINT_STOCK, "credited group stock");
            }
        }
        assertEq(r.fallbackMask, want, "mask == touched down groups");

        for (uint256 id = first; id < first + q; id++) {
            uint256 j = (id - 1) % k;
            assertEq(_stockOf(dr, id), stocks[j], "token stock");
            if (want & (1 << j) != 0) {
                assertEq(redeemer.mintStockOf(dr, id), 0, "fallback: no mint stock");
                assertEq(redeemer.pendingUsdc(dr, id), BACKING_EACH_USDC, "fallback: pending USDC");
            } else {
                assertEq(redeemer.mintStockOf(dr, id), MINT_NET, "credited: mint stock");
                assertEq(redeemer.pendingUsdc(dr, id), 0, "credited: no pending");
            }
        }
        assertEq(
            redeemer.accruedUsdc(dr) - acc0,
            deferredTokens * (uint256(PRICE_USDC) - BACKING_EACH_USDC),
            "P13: creator share accrued"
        );
        for (uint256 j; j < k; j++) {
            uint256 s;
            for (uint256 id = 1; id < first + q; id++) {
                if ((id - 1) % k == j) s += redeemer.mintStockOf(dr, id);
            }
            assertEq(s, redeemer.mintBackingOutstanding(dr, stocks[j]), "outstanding per stock");
        }
        assertEq(usdcT.balanceOf(address(minter)), 0, "P15 USDC");
        assertEq(wethT.balanceOf(address(minter)), 0, "P15 WETH");
        assertEq(address(minter).balance, 0, "P15 ETH");
        assertEq(usdcT.allowance(address(minter), address(redeemer)), 0, "allowance");
        _assertBooks(dr, k, first + q - 1, new address[](0));
    }
}
