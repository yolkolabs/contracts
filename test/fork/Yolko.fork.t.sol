// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseFork} from "../utils/BaseFork.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {Backed721Setup, I721, IPRBalance} from "../utils/Backed721Setup.sol";
import {MockB20} from "../utils/MockB20.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DropController, IYolkoMinterConfig} from "../../src/DropController.sol";
import {SpiritLike} from "../unit/HolderGate.t.sol";

interface IFeedF {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IFiatTokenF {
    function blacklister() external view returns (address);
    function blacklist(address) external;
    function unBlacklist(address) external;
}

interface ICLPoolF {
    function token0() external view returns (address);
    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256);
}

/// Moves a real pool between two mints: exact-input USDC -> stock to itself.
contract PoolMover {
    address immutable usdc;

    constructor(address usdc_) {
        usdc = usdc_;
    }

    /// Buys with up to `usdcIn`, stopping once the stock is ~40 bps dearer (F2.0: on the pinned
    /// block ANTc's pool is ~3x shallower than at the head and a flat 20k $ buy moved it past
    /// the 100 bps feed floor, so the next mint rightly fell back).
    function buy(address pool, uint256 usdcIn) external {
        bool z = ICLPoolF(pool).token0() == usdc;
        (, bytes memory r) = pool.staticcall(abi.encodeWithSignature("slot0()"));
        uint256 p = abi.decode(r, (uint160));
        uint160 lim = uint160(z ? p * (20_000 - 40) / 20_000 : p * (20_000 + 40) / 20_000);
        ICLPoolF(pool).swap(address(this), z, int256(usdcIn), lim, "");
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        IERC20F(usdc).transfer(msg.sender, uint256(a0 > 0 ? a0 : a1));
    }
}

/// D69/D70 on a Base fork (plan Activation Proof 1, 2, 5, 7; D70 Faz 1 fork: 7 stocks
/// x USDC/ETH, per-token backing across a pool move): real Aerodrome CL1/CL2
/// pools and factories, real Chainlink ETH/USD + NVDA feeds and sequencer feed, real
/// USDC/WETH. Each stock is a MockB20 etched over its address (F25: forge cannot run the
/// precompile); the real stock/USDC pool pays out from a dealt mock balance, so the
/// price path is the pool's own. The real B20 transfer is covered by S18 P2/P3 (live
/// eth_call) and the anvil E2E (F35).
/// Run: BASE_FORK=true forge test --match-path test/fork/Yolko.fork.t.sol -vv
/// Gas per tx: add --isolate. Log lines:
///   `stock_mint_gas path=<usdc|eth> qty=<n> run=<i> gas=<n>`
///   `stock_mint_e2e drop=<a> id=<n> stock_in=<n> backing=<n> redeemed=<n>`
///   `stock_mint_cost path=<usdc|eth> qty=<n> paid=<n> fair=<n> dev_bps_x100=<n>`
///   `d70_fork stock=<sym> usdc_a=<n> usdc_b=<n> eth_stock=<n> eth_wei=<n>` (block in the header line)
contract YolkoForkTest is Backed721Setup {
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant ETH_USD_FEED = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address constant SEQUENCER = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
    address constant CL1 = 0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A;
    address constant CL2 = 0x9CB220581b91b0C83223012FE69688b92aD07a76;
    address constant POOL_ETH_CL2_50 = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c;
    address constant POOL_ETH_CL1_100 = 0xb2cc224c1c9feE385f8ad6a55b4d94E92359DC59;
    address constant NVDAC = 0xb20000000000000000000078ee7ce2fE4908108C;
    address constant NVDA_FEED = 0x04689a41629776563E6822F76f2e57D148d28513;
    address constant POOL_NVDA = 0xF668e21993f0ACd7ab00BB1cFbAeD0df28A3C8EC; // CL2 ts10
    uint256 constant USDC_BALANCE_SLOT = 9; // FiatTokenV2_2, low 255 bits (S18)
    uint16 constant STOCK_SLIPPAGE_BPS = 100;

    address holder = makeAddr("holder");
    bool fork;

    struct Stock {
        string sym;
        address token;
        address pool;
        address feed;
    }

    function setUp() public {
        fork = vm.envOr("BASE_FORK", false);
        if (!fork) return;
        BaseFork.select();
        _freshFeed(ETH_USD_FEED, 3600);
        _freshFeed(NVDA_FEED, 26 hours);
        _setUpStack();
        MockB20(NVDAC).mint(POOL_NVDA, 1e12); // 10.000 NVDAc of pool-side liquidity
    }

    modifier onFork() {
        if (!fork || !built) {
            vm.skip(true);
            return;
        }
        _;
    }

    function _deployStock() internal override returns (MockB20) {
        vm.etch(NVDAC, address(new MockB20()).code);
        return MockB20(NVDAC);
    }

    function _stockConfig() internal pure override returns (YolkoRegistry.StockConfig memory) {
        return YolkoRegistry.StockConfig(true, 1, STOCK_SLIPPAGE_BPS, type(uint128).max, NVDA_FEED);
    }

    function _swapConfig(address reg) internal pure override returns (Redeemer.SwapConfig memory) {
        return Redeemer.SwapConfig(reg, WETH, USDC, ETH_USD_FEED, CL1, CL2, SEQUENCER, 100);
    }

    // ------------------------------------------------------------ Activation Proof 1 + 2

    function test_usdc_mint_then_redeem_e2e() public onFork {
        address w = redeemer.walletOf(creator);
        _fundUsdc(holder, 10_000e6);
        vm.deal(holder, 1 ether);
        vm.startPrank(holder);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        vm.recordLogs();
        YolkoMinter.Minted memory m = minter.mintWithUsdc{value: REWARD}(drop, 1, holder, _legsF(POOL_NVDA));
        (uint256 id, uint256 got) = (m.firstTokenId, m.stockIn[0]);
        vm.stopPrank();
        (uint256 stockIn, uint256 paid) = _fromEvent();
        assertEq(stockIn, got, "MintCredited.stockIn == returned");
        assertEq(m.fallbackMask, 0);
        assertEq(paid, PRICE_USDC, "D70: paid == priceUsdc * qty");
        assertEq(IERC20F(NVDAC).balanceOf(w), stockIn, "custody diff == stockIn");
        uint256 net = _backing(stockIn, 1);
        assertEq(redeemer.mintStockOf(drop, id), net);
        assertEq(_backing(drop, id), net);
        assertEq(IERC20F(USDC).balanceOf(holder), 10_000e6 - PRICE_USDC, "exactly the price left");
        _logCost("usdc", 1, PRICE_USDC, _fairUsdc(stockIn)); // paid vs the feed value of the stock bought

        uint256 b0 = IERC20F(NVDAC).balanceOf(holder);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), id);
        uint256 redeemed = IERC20F(NVDAC).balanceOf(holder) - b0;
        assertEq(redeemed, net, "redeem pays mintStockOf, no swap");
        console2.log(string.concat("stock_mint_e2e drop=", vm.toString(drop), " id=%s stock_in=%s backing=%s"), id, stockIn, net);
        console2.log("  redeemed=%s", redeemed);
    }

    function test_eth_mint_nested_realPools_refund() public onFork {
        address w = redeemer.walletOf(creator);
        vm.deal(holder, 10 ether);
        uint256 budget = 1 ether;
        vm.prank(holder);
        vm.recordLogs();
        YolkoMinter.Minted memory m =
            minter.mintWithEth{value: 2 * REWARD + budget}(drop, 2, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
        (uint256 id, uint256 got, uint256 ethIn) = (m.firstTokenId, m.stockIn[0], m.paid);
        assertEq(id, 1);
        assertEq(IERC20F(NVDAC).balanceOf(w), got);
        assertEq(redeemer.mintStockOf(drop, 2), _backing(got, 2));
        assertEq(holder.balance, 10 ether - 2 * REWARD - ethIn, "budget refunded");
        assertEq(address(minter).balance, 0);
        assertEq(IERC20F(WETH).balanceOf(address(minter)), 0);
        assertEq(IERC20F(USDC).balanceOf(address(minter)), 0);
        _logCost("eth", 2, ethIn, _weiForUsdc(2 * PRICE_USDC));
        // The other canonical ETH pool (CL1 ts100) works too.
        vm.prank(holder);
        minter.mintWithEth{value: REWARD + budget}(drop, 1, holder, POOL_ETH_CL1_100, _legsF(POOL_NVDA));
        assertEq(I721(drop).ownerOf(3), holder);
    }

    // @matrix B-12
    function test_eth_budgetBelowCost_reverts() public onFork {
        vm.deal(holder, 1 ether);
        uint256 fair = _weiForUsdc(PRICE_USDC);
        uint256 budget = fair / 2;
        uint256 minted = I721(drop).totalMinted();
        vm.prank(holder);
        (bool ok, bytes memory ret) = address(minter).call{value: REWARD + budget}(
            abi.encodeCall(minter.mintWithEth, (drop, 1, holder, POOL_ETH_CL2_50, _legs1(POOL_NVDA, 0)))
        );
        assertFalse(ok);
        assertEq(bytes4(ret), YolkoMinter.OverMaxIn.selector, "OverMaxIn through the real pool");
        (uint256 owed, uint256 maxIn) = abi.decode(_noSelector(ret), (uint256, uint256));
        assertEq(maxIn, budget, "maxIn = msg.value - fee");
        assertGt(owed, budget, "the pool asked for more WETH");
        assertApproxEqRel(owed, fair, 0.01e18, "owed ~ fair WETH for the price");
        assertEq(I721(drop).totalMinted(), minted);
    }

    function _noSelector(bytes memory r) internal pure returns (bytes memory a) {
        a = new bytes(r.length - 4);
        for (uint256 i; i < a.length; i++) a[i] = r[i + 4];
    }

    /// The SDK quote on the real pool (plan §SDK mint.ts): one simulation of the same call
    /// returns what each group buys (Minted.stockIn); a floor at that quote fills it exactly.
    /// P12 (was: a floor of max reverted with the quote): a floor above it falls back to USDC.
    function test_D70_quoteBySimulation_matchesExecution() public onFork {
        _fundUsdc(holder, 1000e6);
        vm.deal(holder, 1 ether);
        vm.startPrank(holder);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        uint256 snap = vm.snapshotState();
        uint256 quoted = minter.mintWithUsdc{value: REWARD}(drop, 1, holder, _legs1(POOL_NVDA, 0)).stockIn[0];
        vm.revertToState(snap);
        YolkoMinter.Minted memory over =
            minter.mintWithUsdc{value: REWARD}(drop, 1, holder, _legs1(POOL_NVDA, quoted + 1));
        assertEq(over.fallbackMask, 1, "P12: a floor above the quote falls back");
        _assertMintDeferred(drop, 1, 1, 0);
        vm.revertToState(snap);
        YolkoMinter.Minted memory m = minter.mintWithUsdc{value: REWARD}(drop, 1, holder, _legs1(POOL_NVDA, quoted));
        vm.stopPrank();
        assertEq(m.fallbackMask, 0);
        assertEq(m.stockIn[0], quoted, "same block, same call: quote == fill");
    }

    // ------------------------------------------------------------ D70: 7 stocks x USDC/ETH

    /// Activation Proof (dev/fork): per stock, a USDC mint, a pool-moving buy, a second
    /// USDC mint (same paid, different mintStockOf), then an ETH mint; redeem pays the
    /// token's own mint stock. Real pools of every Tier A stock.
    function test_D70_tierAStocks_usdcAndEth_perTokenBacking() public onFork {
        Stock[8] memory ss = _stocks();
        PoolMover mover = new PoolMover(USDC);
        console2.log("d70_fork block=%s", block.number);
        for (uint256 i; i < ss.length; i++) {
            Stock memory st = ss[i];
            if (st.token != NVDAC) {
                vm.etch(st.token, address(new MockB20()).code);
                registry.setStock(st.token, YolkoRegistry.StockConfig(true, 1, STOCK_SLIPPAGE_BPS, type(uint128).max, st.feed));
            }
            MockB20(st.token).mint(st.pool, 1e14);
            _tierAStock(st, mover);
        }
    }

    /// The third mint of a Tier A drop, by ETH: returns the stock landed.
    function _ethMint3(address dr, address h, address pool) internal returns (uint256 e) {
        vm.deal(h, 1 ether);
        vm.prank(h);
        vm.recordLogs();
        uint256 id3;
        uint256 wei_;
        YolkoMinter.Minted memory m =
            minter.mintWithEth{value: REWARD + 0.5 ether}(dr, 1, h, POOL_ETH_CL2_50, _legsF(pool));
        (id3, e, wei_) = (m.firstTokenId, m.stockIn[0], m.paid);
        assertEq(id3, 3);
        console2.log("  eth_stock=%s eth_wei=%s", e, wei_);
    }

    function _tierAStock(Stock memory st, PoolMover mover) internal {
        address dr = _dropOf(st.token);
        address h = makeAddr(string.concat("h-", st.sym));
        uint256 a = _usdcMint(dr, h, st.pool);
        _fundUsdc(address(mover), 20_000e6);
        mover.buy(st.pool, 20_000e6);
        uint256 b = _usdcMint(dr, h, st.pool);
        assertGt(a, 0);
        assertGt(b, 0);
        assertLt(b, a, "after a buy the same USDC buys less stock");
        assertEq(redeemer.mintStockOf(dr, 1), _backing(a, 1));
        assertEq(redeemer.mintStockOf(dr, 2), _backing(b, 1));
        uint256 e = _ethMint3(dr, h, st.pool);
        assertEq(redeemer.mintStockOf(dr, 3), _backing(e, 1));
        assertEq(
            redeemer.mintBackingOutstanding(dr, st.token), _backing(a, 1) + _backing(b, 1) + _backing(e, 1)
        );
        assertEq(redeemer.booked(creator, st.token), IERC20F(st.token).balanceOf(redeemer.walletOf(creator)));
        uint256 b0 = IERC20F(st.token).balanceOf(h);
        vm.prank(h);
        I721(dr).safeTransferFrom(h, address(redeemer), 2);
        assertEq(IERC20F(st.token).balanceOf(h) - b0, _backing(b, 1), "redeem pays token 2's own stock");
        console2.log(string.concat("d70_fork stock=", st.sym, " usdc_a=%s usdc_b=%s"), a, b);
    }

    // ------------------------------------------------------------ Activation Proof 5

    /// D91: the lean drop has no public sale or presale at all (no such selector).
    // @matrix C-25
    function test_noPublicOrPresaleOnFork() public onFork {
        vm.deal(holder, 1 ether);
        uint256 minted = I721(drop).totalMinted();
        vm.startPrank(holder);
        // Empty revert data = the drop has no such selector.
        (bool ok, bytes memory ret) = drop.call{value: REWARD}(
            abi.encodeWithSignature("mintWithRewards(address,uint256,string,address)", holder, 1, "", address(0))
        );
        assertFalse(ok);
        assertEq(ret.length, 0, "mintWithRewards: no selector");
        (ok, ret) = drop.call{value: REWARD}(
            abi.encodeWithSignature("purchasePresale(uint256,uint256,uint256,bytes32[])", 1, 1, 0, new bytes32[](0))
        );
        assertFalse(ok);
        assertEq(ret.length, 0, "purchasePresale: no selector");
        (ok, ret) = drop.call{value: REWARD}(abi.encodeWithSignature("purchase(uint256)", 1));
        assertFalse(ok);
        assertEq(ret.length, 0, "purchase: no selector");
        vm.stopPrank();
        assertEq(I721(drop).totalMinted(), minted);
        deployer.verifyDrop(stack, drop);
    }

    function test_harvestAndConvert_realPools_withinFeedBounds() public onFork {
        _mint(drop, holder, 1);
        uint256 mintShare = redeemer.mintStockOf(drop, 1);
        _payRoyalty(drop, 1, 0.1 ether);
        uint256 out = redeemer.harvestAndConvert(drop, 1, Redeemer.Route(POOL_ETH_CL2_50, POOL_NVDA, 0));
        uint256 ethBack = 0.1 ether * 5000 / 10_000;
        ethBack -= ethBack * R3_BPS / 10_000;
        uint256 fair = _fairStockFromWei(ethBack);
        console2.log("harvest_convert eth_in=%s stock=%s fair_stock=%s", ethBack, out, fair);
        assertGe(out, fair * (10_000 - 100 - STOCK_SLIPPAGE_BPS) / 10_000, "within both bands");
        assertLe(out, fair * 10_100 / 10_000);
        assertEq(redeemer.royaltyStock(drop, 1), out);
        assertEq(redeemer.pendingEth(drop, 1), 0);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(IERC20F(NVDAC).balanceOf(holder), mintShare + out);
    }

    function test_harvestAndConvert_failures_stayPending() public onFork {
        _mint(drop, holder, 1);
        _payRoyalty(drop, 1, 0.1 ether);
        redeemer.harvest(drop, 1);
        uint256 pend = redeemer.pendingEth(drop, 1);
        // Canonical pool of another pair as the ETH leg.
        assertEq(redeemer.harvestAndConvert(drop, 1, Redeemer.Route(POOL_NVDA, POOL_NVDA, 0)), 0);
        // Stale ETH feed.
        _mockFeed(ETH_USD_FEED, block.timestamp - 3601);
        assertEq(redeemer.harvestAndConvert(drop, 1, Redeemer.Route(POOL_ETH_CL2_50, POOL_NVDA, 0)), 0);
        vm.clearMockedCalls();
        _freshFeed(ETH_USD_FEED, 3600);
        _freshFeed(NVDA_FEED, 26 hours);
        // Caller's floor above the pool.
        assertEq(redeemer.harvestAndConvert(drop, 1, Redeemer.Route(POOL_ETH_CL2_50, POOL_NVDA, type(uint128).max)), 0);
        assertEq(redeemer.pendingEth(drop, 1), pend, "pending after every failure");
        assertGt(redeemer.harvestAndConvert(drop, 1, Redeemer.Route(POOL_ETH_CL2_50, POOL_NVDA, 0)), 0);
    }

    /// FR-1 (plan fr1-stuck-usdc, adım 4): real Base USDC. A redeem while Circle has the
    /// payee blacklisted leaves the USDC backing owed to the holder; after unBlacklist the
    /// release pays the holder exactly that backing.
    function test_FR1_realUsdc_blacklistedPayee_redeem_thenRelease() public onFork {
        _mint(drop, holder, 1);
        address p = redeemer.payeeOf(drop, 1);
        _fundUsdc(p, 300e6);
        redeemer.harvest(drop, 1);
        uint256 pend = redeemer.pendingUsdc(drop, 1);
        assertGt(pend, 0);
        uint256 h0 = IERC20F(USDC).balanceOf(holder);
        address bl = IFiatTokenF(USDC).blacklister();
        vm.prank(bl);
        IFiatTokenF(USDC).blacklist(p);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(IERC20F(USDC).balanceOf(holder), h0, "nothing left the blacklisted payee");
        assertEq(redeemer.stuckUsdcTo(drop, 1), holder);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.StillStuck.selector, drop, 1));
        redeemer.releaseStuckUsdc(drop, 1);

        vm.prank(bl);
        IFiatTokenF(USDC).unBlacklist(p);
        assertEq(redeemer.releaseStuckUsdc(drop, 1), pend);
        assertEq(IERC20F(USDC).balanceOf(holder) - h0, pend, "holder gets the stuck backing");
        assertEq(IERC20F(USDC).balanceOf(p), 0);
        assertEq(redeemer.pendingUsdc(drop, 1), 0);
    }

    // ------------------------------------------------------------ D92–D94 (flat fee plan 2026-11-29)

    /// Activation Proof (plan): the default terms, 1 $ at 100 % backing, on the real NVDA
    /// pool by USDC and by ETH: the card keeps every unit of stock its mint bought, the
    /// creator and R3 get none, the Treasury gets the whole fee.
    function test_D93_oneDollar_fullBacking_realPools() public onFork {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 1e6;
        p.backingBps = 10_000;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
        uint256 t0 = IPRBalance(pr).balanceOf(treasury);
        _fundUsdc(holder, 1e6);
        vm.deal(holder, 1 ether);
        vm.startPrank(holder);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        YolkoMinter.Minted memory m = minter.mintWithUsdc{value: REWARD}(dr, 1, holder, _legsF(POOL_NVDA));
        (uint256 id, uint256 got) = (m.firstTokenId, m.stockIn[0]);
        m = minter.mintWithEth{value: REWARD + 0.01 ether}(dr, 1, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
        (uint256 id2, uint256 got2, uint256 ethIn) = (m.firstTokenId, m.stockIn[0], m.paid);
        vm.stopPrank();
        assertGt(got, 0, "1 USDC buys a positive amount of an 8-decimal stock");
        assertEq(redeemer.mintStockOf(dr, id), got, "D93: the card keeps all of it");
        assertEq(redeemer.mintStockOf(dr, id2), got2);
        assertEq(redeemer.creatorStock(dr, NVDAC), 0);
        assertEq(IPRBalance(pr).balanceOf(treasury) - t0, 2 * REWARD, "D92: the whole fee");
        assertEq(redeemer.booked(creator, NVDAC), IERC20F(NVDAC).balanceOf(redeemer.walletOf(creator)));
        console2.log("d93_fork one_dollar usdc_stock=%s eth_stock=%s eth_wei=%s", got, got2, ethIn);
        console2.log("  fair_usdc_of_usdc_stock=%s", _fairUsdc(got));
    }

    /// D94: a free drop on the fork: no swap, 0 backing, the fee alone, all to the Treasury.
    function test_D94_freeMint_realStack_zeroBacking() public onFork {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 0;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        uint256 t0 = IPRBalance(pr).balanceOf(treasury);
        vm.deal(holder, 1 ether);
        vm.prank(holder);
        YolkoMinter.Minted memory m = minter.mintWithEth{value: REWARD}(dr, 1, holder, POOL_ETH_CL2_50, _legs1(POOL_NVDA, 0));
        uint256 id = m.firstTokenId;
        assertEq(_sum(m.stockIn) + m.paid, 0);
        assertEq(redeemer.mintStockOf(dr, id), 0);
        assertEq(I721(dr).ownerOf(id), holder);
        assertEq(IPRBalance(pr).balanceOf(treasury) - t0, REWARD);
    }

    /// D101: a waived drop on the real pools: USDC and ETH mints with no fee, the
    /// Treasury's ProtocolRewards balance unchanged, backing as on a paid drop; the old
    /// fee on the USDC path is WrongFee, the ETH budget's rest comes back.
    function test_D101_waivedDrop_realPools_noFee() public onFork {
        vm.prank(treasury); // feeWaiverAdmin at deploy (K6)
        minter.setFeeWaiver(creator, true);
        DropController.DropParams memory p = _params();
        p.noMintFee = true;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        uint256 t0 = IPRBalance(pr).balanceOf(treasury);

        _fundUsdc(holder, 10_000e6);
        vm.deal(holder, 10 ether);
        vm.startPrank(holder);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.WrongFee.selector, REWARD, 0));
        minter.mintWithUsdc{value: REWARD}(dr, 1, holder, _legsF(POOL_NVDA));
        YolkoMinter.Minted memory m = minter.mintWithUsdc(dr, 1, holder, _legsF(POOL_NVDA));
        assertGt(m.stockIn[0], 0);
        assertEq(redeemer.mintStockOf(dr, m.firstTokenId), _backing(m.stockIn[0], 1));

        YolkoMinter.Minted memory e =
            minter.mintWithEth{value: 1 ether}(dr, 1, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
        vm.stopPrank();
        assertGt(e.stockIn[0], 0);
        assertEq(holder.balance, 10 ether - e.paid, "only the swap's wei spent");
        assertEq(IPRBalance(pr).balanceOf(treasury), t0, "D101: no fee");
        assertEq(address(minter).balance, 0);
        assertEq(IERC20F(USDC).balanceOf(address(minter)), 0);
    }

    /// Holder gate F1 (plan 2026-12-05): access = REAL Base USDC (a FiatToken proxy, 6 decimals) at
    /// 1,000 USDC, bonus = a Spirit-like ERC721, on the real pools. Proves (a) the 100k-gas staticcall
    /// reads a real proxy ERC20 (a cap too small would read as "not a holder" here), (b) a holder
    /// mints saleMax + 1 only after a claim, USDC and ETH paths alike, (c) a wallet under the threshold
    /// gets NotHolder.
    function test_holderGate_realUsdcAccess_andBonus_realPools() public onFork {
        SpiritLike spirit = new SpiritLike();
        DropController.DropParams memory p = _params();
        p.maxPerAddress = 2;
        IYolkoMinterConfig.Rules memory r;
        r.accessToken = USDC;
        r.accessKind = 1;
        r.accessThreshold = 1_000e6;
        r.bonusToken = address(spirit);
        r.bonusExtra = 1;
        vm.prank(creator);
        address dr = controller.createDropWithGate(p, r);

        _fundUsdc(holder, 10_000e6);
        vm.deal(holder, 10 ether);
        spirit.mint(holder, 1);
        vm.startPrank(holder);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        minter.mintWithUsdc{value: REWARD * 2}(dr, 2, holder, _legsF(POOL_NVDA));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 3, 2));
        minter.mintWithUsdc{value: REWARD}(dr, 1, holder, _legsF(POOL_NVDA));
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        minter.claimBonus(dr, ids);
        YolkoMinter.Minted memory m =
            minter.mintWithEth{value: REWARD + 1 ether}(dr, 1, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
        vm.stopPrank();
        assertGt(m.stockIn[0], 0, "the bonus mint swapped on the real pool");
        assertEq(minter.mintedTo(dr, holder), 3);

        address poor = makeAddr("poor");
        _fundUsdc(poor, 999e6);
        vm.deal(poor, 1 ether);
        vm.startPrank(poor);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotHolder.selector, USDC, 1_000e6));
        minter.mintWithUsdc{value: REWARD}(dr, 1, poor, _legsF(POOL_NVDA));
        vm.stopPrank();
    }

    // ------------------------------------------------------------ Activation Proof 7 (R-13)

    /// Full mint call gas, per path, qty 1 and 5, n = 3 each after a warm-up mint
    /// (the first mint of a creator deploys the custody wallet; logged as run=0).
    /// D70: one mintStockOf SSTORE per token is inside these numbers.
    /// E-31: asserted below the SDK's ceiling (90 % of the 2^24 per-tx gas cap), incl. one
    /// MAX_MINT_QTY_PER_TX (100, the Yolko source repository mint.ts) chunk per path.
    // @matrix E-31
    function test_gas_fullMint_paths() public onFork {
        _fundUsdc(holder, 1_000_000e6);
        vm.deal(holder, 100 ether);
        vm.startPrank(holder);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        uint256[2] memory qs = [uint256(1), 5];
        for (uint256 qi; qi < 2; qi++) {
            uint256 q = qs[qi];
            for (uint256 run; run < 4; run++) {
                minter.mintWithUsdc{value: REWARD * q}(drop, q, holder, _legsF(POOL_NVDA));
                console2.log("stock_mint_gas path=usdc qty=%s run=%s gas=%s", q, run, vm.lastCallGas().gasTotalUsed);
                assertLt(vm.lastCallGas().gasTotalUsed, SDK_GAS_CEILING, "usdc chunk under the cap");
                minter.mintWithEth{value: REWARD * q + 10 ether}(drop, q, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
                console2.log("stock_mint_gas path=eth qty=%s run=%s gas=%s", q, run, vm.lastCallGas().gasTotalUsed);
                assertLt(vm.lastCallGas().gasTotalUsed, SDK_GAS_CEILING, "eth chunk under the cap");
            }
        }
        minter.mintWithUsdc{value: REWARD * 100}(drop, 100, holder, _legsF(POOL_NVDA));
        console2.log("stock_mint_gas path=usdc qty=100 run=0 gas=%s", vm.lastCallGas().gasTotalUsed);
        assertLt(vm.lastCallGas().gasTotalUsed, SDK_GAS_CEILING, "usdc qty 100 under the cap");
        minter.mintWithEth{value: REWARD * 100 + 50 ether}(drop, 100, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
        console2.log("stock_mint_gas path=eth qty=100 run=0 gas=%s", vm.lastCallGas().gasTotalUsed);
        assertLt(vm.lastCallGas().gasTotalUsed, SDK_GAS_CEILING, "eth qty 100 under the cap");
        vm.stopPrank();
    }

    /// Waitlist GTM plan Faz 2: a gated drop on real pools. Plain mint reverts Gated()
    /// in the window; pass mints by USDC and by ETH go through up to the window limit (2);
    /// after `until` the plain path takes the rest up to the sale limit (5).
    function test_gate_usdcAndEth_realPools() public onFork {
        (address signer, uint256 key) = makeAddrAndKey("gate-signer");
        uint64 start = uint64(block.timestamp + 60);
        DropController.DropParams memory p = _params();
        p.saleStart = start;
        p.duration = 1 days;
        p.maxPerAddress = 5;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
        vm.prank(creator);
        minter.setGate(dr, signer, start + 1 hours, 2);
        vm.warp(start);

        _fundUsdc(holder, 10 * uint256(PRICE_USDC));
        vm.deal(holder, 10 ether);
        vm.startPrank(holder);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithUsdc{value: REWARD}(dr, 1, holder, _legsF(POOL_NVDA));
        vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithEth{value: REWARD + 1 ether}(dr, 1, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
        YolkoMinter.MintPass memory ps = _gatePass(key, dr, holder, start + 600);
        uint256 got = minter.mintWithUsdcPass{value: REWARD}(dr, 1, holder, _legsF(POOL_NVDA), ps).stockIn[0];
        assertGt(got, 0);
        uint256 ethIn =
            minter.mintWithEthPass{value: REWARD + 1 ether}(dr, 1, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA), ps).paid;
        assertGt(ethIn, 0);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 3, 2));
        minter.mintWithUsdcPass{value: REWARD}(dr, 1, holder, _legsF(POOL_NVDA), ps);
        vm.warp(start + 1 hours);
        minter.mintWithUsdc{value: 3 * REWARD}(dr, 3, holder, _legsF(POOL_NVDA));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 6, 5));
        minter.mintWithEth{value: REWARD + 1 ether}(dr, 1, holder, POOL_ETH_CL2_50, _legsF(POOL_NVDA));
        vm.stopPrank();
        assertEq(I721(dr).balanceOf(holder), 5);
        assertEq(minter.mintedTo(dr, holder), 5);
        assertEq(address(minter).balance, 0);
        console2.log("gate_fork_e2e drop=%s usdc_stock=%s eth_in=%s", dr, got, ethIn);
    }

    // ------------------------------------------------------------ helpers

    function _gatePass(uint256 key, address dr, address to, uint256 deadline)
        internal
        view
        returns (YolkoMinter.MintPass memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, minter.mintPassDigest(dr, to, deadline));
        return YolkoMinter.MintPass(deadline, abi.encodePacked(r, s, v));
    }

    function _fundUsdc(address who, uint256 amount) internal {
        vm.store(USDC, keccak256(abi.encode(who, USDC_BALANCE_SLOT)), bytes32(amount));
        assertEq(IERC20F(USDC).balanceOf(who), amount, "USDC slot premise");
    }

    /// D99 P8: the fork's single-stock leg on `pool`, floor 1 unit per token.
    function _legsF(address pool) internal pure returns (YolkoMinter.Legs memory) {
        return _legs1(pool, 1);
    }

    /// Fork USDC path (D70): real USDC, the NVDAc pool, floor 1 per token.
    function _mint(address dr, address to, uint256 q) internal override returns (uint256 firstId) {
        _fundUsdc(to, uint256(PRICE_USDC) * q);
        vm.deal(to, to.balance + REWARD * q);
        vm.startPrank(to);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        firstId = minter.mintWithUsdc{value: REWARD * q}(dr, q, to, _legsF(POOL_NVDA)).firstTokenId;
        vm.stopPrank();
    }

    function _usdcMint(address dr, address h, address pool) internal returns (uint256 got) {
        _fundUsdc(h, PRICE_USDC);
        vm.deal(h, 1 ether);
        vm.startPrank(h);
        IERC20F(USDC).approve(address(minter), type(uint256).max);
        vm.recordLogs();
        got = minter.mintWithUsdc{value: REWARD}(dr, 1, h, _legsF(pool)).stockIn[0];
        vm.stopPrank();
        (uint256 stockIn, uint256 paid) = _fromEvent();
        assertEq(stockIn, got);
        assertEq(paid, PRICE_USDC, "D70: paid == priceUsdc in every mint");
        assertEq(IERC20F(USDC).balanceOf(h), 0);
    }

    function _dropOf(address token) internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.stocks = _one(token);
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    function _stocks() internal pure returns (Stock[8] memory ss) {
        ss[0] = Stock("SNDKc", 0xb200000000000000000000397293Cb8cda9a10c5, 0x2836e062a3fe75943a7F4A552E2365b98E414E75, 0x388b0dC46C0Fb05A74BeE0994fa5b02c6Fcca2eA);
        ss[1] = Stock("GOOGLc", 0xb2000000000000000000002D0BA3164cc74f58B7, 0x16c70F04C3080a127486Cdf5a4C33c066bBF47C3, 0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2);
        ss[2] = Stock("NVDAc", NVDAC, POOL_NVDA, NVDA_FEED);
        ss[3] = Stock("SPCXc", 0xb2000000000000000000007b9fcbd005511aCBd5, 0x880dB7Dda4407D99508574E680d067D1164B3cFE, 0x6A634B235903C4ad6376892180d6fF8612e3Fa68);
        ss[4] = Stock("METAc", 0xb2000000000000000000008bC8786B856E61707C, 0xd072410fa13D242e1d53721Bcf7AF02e3455DC96, 0x6526aE6797A76123638b863AeE4dD27Ba4E4b27D);
        ss[5] = Stock("MSFTc", 0xB200000000000000000000Ab99cFa739E253872B, 0x2740C0faAb738F6e346e545fDE02aEF9B1A01ee7, 0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c);
        ss[6] = Stock("AAPLc", 0xb200000000000000000000C2e324d24d7eEcd1fb, 0xF5FCB9CDAFcE67d50AfEf298F88E709d2B946BA6, 0x787f13dEa48Db0897CbCDD985de77809D837F988);
        ss[7] = Stock("ANTc", 0xb20000000000000000000016e38FD364d271Ba28, 0x599C4225FE90214795a0be228D20d7680f8CED15, 0xeEDc7412E991a3F2BD693eb2aC7fB0F27d4660dA);
    }

    /// P32 per-token net of `per` stock at the test drop's rates (independent of the contract).
    function _net(uint256 per) internal pure returns (uint256) {
        return per * BACKING_BPS / 10_000;
    }

    /// A token's backing from a mint of `q` that landed `got` stock (D92: no fee slice).
    function _backing(uint256 got, uint256 q) internal pure returns (uint256) {
        return _net(got / q);
    }

    /// P17: the stock of the mint's one group from the Redeemer's MintCredited, `paid` from
    /// YolkoMinter's StockMinted (same transaction).
    function _fromEvent() internal returns (uint256 stockIn, uint256 paid) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seenIn;
        bool seenPaid;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(redeemer) && logs[i].topics[0] == Redeemer.MintCredited.selector) {
                (,, stockIn,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
                seenIn = true;
            }
            if (logs[i].emitter == address(minter) && logs[i].topics[0] == YolkoMinter.StockMinted.selector) {
                (,,, paid) = abi.decode(logs[i].data, (uint256, uint256, uint8, uint256));
                seenPaid = true;
            }
        }
        require(seenIn && seenPaid, "no MintCredited / StockMinted");
    }

    /// USDC (6) fair for `stockAmt` (8) at the NVDA feed (8): stock * px / 1e10.
    function _fairUsdc(uint256 stockAmt) internal view returns (uint256) {
        (, int256 px,,,) = IFeedF(NVDA_FEED).latestRoundData();
        return stockAmt * uint256(px) / 1e10;
    }

    /// wei for `usdcAmt` (6) at the ETH/USD feed (8): usdc * 1e20 / ethUsd.
    uint256 constant SDK_GAS_CEILING = (uint256(1) << 24) * 90 / 100; // the Yolko source repository topUp/mint ceiling

    function _weiForUsdc(uint256 usdcAmt) internal view returns (uint256) {
        (, int256 e,,,) = IFeedF(ETH_USD_FEED).latestRoundData();
        return usdcAmt * 1e20 / uint256(e);
    }

    function _fairStockFromWei(uint256 wei_) internal view returns (uint256) {
        (, int256 px,,,) = IFeedF(NVDA_FEED).latestRoundData();
        (, int256 e,,,) = IFeedF(ETH_USD_FEED).latestRoundData();
        return wei_ * uint256(e) / uint256(px) / 1e10;
    }

    function _logCost(string memory path, uint256 q, uint256 paid, uint256 fair) internal pure {
        int256 dev = (int256(paid) - int256(fair)) * 1e6 / int256(fair);
        console2.log(string.concat("stock_mint_cost path=", path, " qty=%s paid=%s fair=%s"), q, paid, fair);
        console2.log(string.concat("  dev_bps_x100=", vm.toString(dev)));
    }

    function _freshFeed(address feed, uint256 maxAge) internal {
        (uint80 id, int256 a, uint256 s, uint256 u, uint80 ans) = IFeedF(feed).latestRoundData();
        if (block.timestamp - u <= maxAge) return;
        console2.log("stock_mint_feed_mocked feed=%s age_s=%s", feed, block.timestamp - u);
        vm.mockCall(feed, abi.encodeWithSelector(IFeedF.latestRoundData.selector), abi.encode(id, a, s, block.timestamp, ans));
    }

    function _mockFeed(address feed, uint256 updatedAt) internal {
        (uint80 id, int256 a, uint256 s,, uint80 ans) = IFeedF(feed).latestRoundData();
        vm.mockCall(feed, abi.encodeWithSelector(IFeedF.latestRoundData.selector), abi.encode(id, a, s, updatedAt, ans));
    }
}
