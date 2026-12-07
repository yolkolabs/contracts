// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Deploy721Stack} from "../../script/Deploy721Stack.s.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoRegistry} from "../../src/YolkoRegistry.sol";
import {DropController} from "../../src/DropController.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {MockB20} from "./MockB20.sol";
import {MockWETH, MockUSDC} from "./MockTokens.sol";
import {MockCLPool, MockCLFactory, MockFeed} from "./MockCL.sol";

/// Local (no fork) D69 721 stack on the D91 lean drop: our L0 ProtocolRewards (l0/out),
/// then script/Deploy721Stack.s.sol in the real order (Redeemer, YolkoDrop impl,
/// YolkoMinter, DropController), read back by its verifier. Drops are EIP-1167 clones
/// created through DropController by `creator` (verifyDrop checks the clone, the royalty
/// receiver and the YolkoMinter sale). Every drop is priced in
/// USDC (D70) and backed by `stock`, a MockB20 allowlisted in a real YolkoRegistry.
/// Swap side: mock Aerodrome CL factories and fixed-price pools (WETH/USDC at
/// ETH_PRICE, USDC/stock at STOCK_PRICE), mock Chainlink feeds and sequencer feed, so
/// every payment path and the harvest conversion run locally. The fork suites
/// override `_swapConfig` / `_deployStock` / `_stockConfig` with Base's.
abstract contract Backed721Setup is Test {
    uint256 constant REWARD = 0.000777 ether; // YolkoMinter.MINT_FEE
    uint128 constant PRICE_USDC = 75e6; // D70: 75 USDC per NFT
    /// Stock one token buys at the mock pool's starting price (150 USDC per stock).
    uint128 constant MINT_STOCK = 0.5e8; // 0.5 stock (8 decimals)
    uint16 constant BACKING_BPS = 5000;
    uint16 constant ROYALTY_BACKING_BPS = 5000;
    uint16 constant R3_BPS = 1000; // D78: royalty R3
    uint16 constant ROYALTY_BPS = 500;
    int256 constant ETH_PRICE = 3000e8;
    int256 constant STOCK_PRICE = 150e8;
    // Per-token mint split of MINT_STOCK (stock units): the NFT keeps MINT_STOCK × backing,
    // the creator the rest (P32: no mint R3).
    uint256 constant MINT_NET = uint256(MINT_STOCK) * BACKING_BPS / 10_000;
    uint256 constant MINT_CREATOR = MINT_STOCK - MINT_NET;
    // D92: the fee has no backing slice; a token's backing is its price's stock alone.
    uint256 constant MINT_BACKING = MINT_NET; // mintStockOf of a token minted at the mock price
    uint256 constant MINT_GOT = MINT_STOCK; // stock one token's mint lands in custody
    uint32 constant DURATION = 30 days; // D79 maximum
    uint64 constant SUPPLY = 1000; // D79 maximum

    Deploy721Stack.Stack stack;
    Deploy721Stack deployer;
    Redeemer redeemer;
    YolkoMinter minter;
    DropController controller;
    address pr;
    address drop;
    address creator = makeAddr("creator");
    address feeSink = makeAddr("fee-sink");
    address treasury = makeAddr("treasury-safe");
    YolkoRegistry registry;
    MockB20 stock;
    bool built;
    MockWETH wethT;
    MockUSDC usdcT;
    MockCLFactory cl1;
    MockCLFactory cl2;
    MockCLPool ethPool; // WETH/USDC
    MockCLPool stockPool; // USDC/stock
    MockFeed ethFeed;
    MockFeed stockFeed;
    MockFeed sequencer;

    function _setUpStack() internal {
        built = true; // no external build step since D91 (the lean drop compiles with src/)
        pr = _createL0("ProtocolRewards");
        registry = new YolkoRegistry(address(this));
        stock = _deployStock();
        Redeemer.SwapConfig memory sc = _swapConfig(address(registry));
        registry.setStock(address(stock), _stockConfig());
        deployer = new Deploy721Stack();
        Deploy721Stack.Params memory p = Deploy721Stack.Params(treasury, pr, feeSink, sc);
        stack = deployer.deployStack(p, address(deployer));
        deployer.verifyStack(stack, p);
        redeemer = Redeemer(payable(stack.redeemer));
        minter = YolkoMinter(stack.yolkoMinter);
        controller = DropController(stack.controller);
        drop = _newDrop(creator);
    }

    function _deployStock() internal virtual returns (MockB20) {
        return new MockB20();
    }

    function _stockConfig() internal virtual returns (YolkoRegistry.StockConfig memory) {
        return YolkoRegistry.StockConfig(true, 1, 100, type(uint128).max, address(stockFeed));
    }

    /// Mock tokens, CL factories, fixed-price pools and feeds (see contract notes).
    function _swapConfig(address reg) internal virtual returns (Redeemer.SwapConfig memory) {
        wethT = new MockWETH();
        usdcT = new MockUSDC();
        cl1 = new MockCLFactory();
        cl2 = new MockCLFactory();
        // WETH/USDC: USDC (6) per WETH (18) at ETH_PRICE; USDC/stock: stock (8) per USDC (6) at STOCK_PRICE.
        ethPool = new MockCLPool(address(wethT), address(usdcT), 50, uint256(ETH_PRICE) / 100, 1e18);
        stockPool = new MockCLPool(address(usdcT), address(stock), 10, 1e8, uint256(STOCK_PRICE) / 100);
        cl2.register(ethPool);
        cl1.register(stockPool);
        usdcT.mint(address(ethPool), 1e15);
        vm.deal(address(this), address(this).balance + 1000 ether);
        wethT.deposit{value: 1000 ether}();
        wethT.transfer(address(ethPool), 1000 ether);
        stock.mint(address(stockPool), 1e14);
        ethFeed = new MockFeed(8, ETH_PRICE);
        stockFeed = new MockFeed(8, STOCK_PRICE);
        sequencer = new MockFeed(0, 0);
        vm.warp(1_800_000_000); // sequencer up since startedAt = 1: grace (AUD-04) long passed
        ethFeed.set(ETH_PRICE, 1, block.timestamp);
        stockFeed.set(STOCK_PRICE, 1, block.timestamp);
        return Redeemer.SwapConfig(
            reg, address(wethT), address(usdcT), address(ethFeed), address(cl1), address(cl2), address(sequencer), 100
        );
    }

    modifier whenBuilt() {
        if (!built) {
            vm.skip(true);
            return;
        }
        _;
    }

    function _params() internal view returns (DropController.DropParams memory) {
        return DropController.DropParams(
            "t", "T", SUPPLY, ROYALTY_BPS, PRICE_USDC, 0, 0, DURATION,
            "ipfs://base/", "ipfs://contract", BACKING_BPS, ROYALTY_BACKING_BPS, _one(address(stock)), false
        );
    }

    function _one(address a) internal pure returns (address[] memory xs) {
        xs = new address[](1);
        xs[0] = a;
    }

    /// D99 P8: one leg per stock of a single-stock drop (`stockPool`, floor `minPerToken`).
    function _legs1(address pool, uint256 minPerToken) internal pure returns (YolkoMinter.Legs memory l) {
        l.pools = _one(pool);
        l.minStockOutPerToken = new uint256[](1);
        l.minStockOutPerToken[0] = minPerToken;
    }

    function _legs() internal view returns (YolkoMinter.Legs memory) {
        return _legs1(address(stockPool), 0);
    }

    /// createDrop through the real DropController, then the D69 per-drop verifier.
    function _newDrop(address creator_) internal returns (address dr) {
        vm.prank(creator_);
        dr = controller.createDrop(_params());
        deployer.verifyDrop(stack, dr);
    }

    /// USDC path (D70): `to` gets exactly `priceUsdc * q` USDC, approves and mints for
    /// itself on the drop's stock pool. Returns the first id.
    function _mint(address dr, address to, uint256 q) internal virtual returns (uint256 firstId) {
        uint256 pay = uint256(minter.saleOf(dr).priceUsdc) * q;
        usdcT.mint(to, pay);
        vm.deal(to, to.balance + REWARD * q);
        vm.startPrank(to);
        usdcT.approve(address(minter), pay);
        firstId = minter.mintWithUsdc{value: REWARD * q}(dr, q, to, _legs()).firstTokenId;
        vm.stopPrank();
    }

    /// Moves the mock USDC/stock pool to `stockPerUsdcNum / stockPerUsdcDen` raw stock
    /// per raw USDC, whichever token sorts first.
    function _setStockPrice(uint256 stockPerUsdcNum, uint256 stockPerUsdcDen) internal {
        if (stockPool.token0() == address(usdcT)) stockPool.setPrice(stockPerUsdcNum, stockPerUsdcDen);
        else stockPool.setPrice(stockPerUsdcDen, stockPerUsdcNum);
    }

    /// A marketplace paying royalty (plain call, like Seaport's native transfer).
    function _payRoyalty(address dr, uint256 id, uint256 amount) internal {
        address mkt = makeAddr("marketplace");
        address payee = redeemer.payeeOf(dr, id); // before the prank: a view call would consume it
        vm.deal(mkt, amount);
        vm.prank(mkt);
        (bool ok,) = payee.call{value: amount}("");
        require(ok, "royalty send");
    }

    /// D37: claim over every drop of the creator.
    function _claimAll(address c) internal returns (uint256) {
        return redeemer.claim(c, redeemer.dropsOf(c));
    }

    function _route() internal view returns (Redeemer.Route memory) {
        return Redeemer.Route(address(ethPool), address(stockPool), 0);
    }

    /// Σ of the stock ledger rows of one drop in `stk` (every row sits in the creator's wallet).
    function _dropStockRows(address dr, address stk, uint256 maxId, address[] memory holders)
        internal
        view
        returns (uint256 s)
    {
        s = redeemer.mintBackingOutstanding(dr, stk) + redeemer.creatorStock(dr, stk);
        address[] memory st = redeemer.stocksOf(dr);
        for (uint256 i = 1; i <= maxId; i++) {
            if (st[(i - 1) % st.length] != stk) continue;
            s += redeemer.royaltyStock(dr, i) + redeemer.topUpStockOf(dr, i); // D98
        }
        for (uint256 i; i < holders.length; i++) {
            s += redeemer.claimableStock(dr, stk, holders[i]);
        }
    }

    /// The single-stock drops of the older suites: `stock`.
    function _dropStockRows(address dr, uint256 maxId, address[] memory holders) internal view returns (uint256) {
        return _dropStockRows(dr, address(stock), maxId, holders);
    }

    /// P18: the amount half of backingOf.
    function _backing(address dr, uint256 id) internal view returns (uint256 amount) {
        (, amount) = redeemer.backingOf(dr, id);
    }

    /// Σ of a mint's `Minted.stockIn` (every group's stock).
    function _sum(uint256[] memory xs) internal pure returns (uint256 s) {
        for (uint256 i; i < xs.length; i++) {
            s += xs[i];
        }
    }

    /// P12/P13: tokens firstId .. firstId + q - 1 of a single-stock drop fell back to USDC:
    /// no mint stock, each token's backing share waits on its payee as pendingUsdc, the
    /// creator's share joined accruedUsdc (`accrued0` = accruedUsdc before the mint).
    function _assertMintDeferred(address dr, uint256 firstId, uint256 q, uint256 accrued0) internal view {
        uint256 price = minter.saleOf(dr).priceUsdc;
        uint256 each = price * redeemer.collectionOf(dr).backingBps / 10_000;
        for (uint256 id = firstId; id < firstId + q; id++) {
            assertEq(redeemer.mintStockOf(dr, id), 0, "P12: no mint stock");
            assertEq(redeemer.pendingUsdc(dr, id), each, "P13: backing as pending USDC");
            assertGe(MockUSDC(redeemer.usdc()).balanceOf(redeemer.payeeOf(dr, id)), each, "P13: USDC on the payee");
        }
        assertEq(redeemer.accruedUsdc(dr) - accrued0, q * (price - each), "P13: creator's share accrued");
    }

    /// D35 royalty split at the drop's rates (R3 on the whole royalty, the backing's slice carved first).
    function _rFee(uint256 x) internal pure returns (uint256) {
        return x * R3_BPS / 10_000;
    }

    function _rBack(uint256 x) internal pure returns (uint256) {
        uint256 g = x * ROYALTY_BACKING_BPS / 10_000;
        return g - g * R3_BPS / 10_000;
    }

    function _rCreator(uint256 x) internal pure returns (uint256) {
        return x - _rFee(x) - _rBack(x);
    }

    function _createL0(string memory name) internal returns (address a) {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/l0/out/", name, ".json"));
        bytes memory code = vm.parseJsonBytes(json, ".creationCode");
        assembly {
            a := create(0, add(code, 0x20), mload(code))
        }
        require(a != address(0), "l0 create failed");
    }

    receive() external payable {}
}

/// A holder that cannot take ETH (a contract wallet without receive()).
contract EthRejecter {
    function send(address drop, address to, uint256 id) external {
        I721(drop).safeTransferFrom(address(this), to, id);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
}

/// The lean drop's ERC-721 + ERC-2981 surface as the suites use it (D91: no sale, no
/// totalSupply; `totalMinted` counts every id ever minted, burned ones included).
interface I721 {
    function royaltyInfo(uint256, uint256) external view returns (address, uint256);
    function burn(uint256) external;
    function safeTransferFrom(address, address, uint256) external;
    function safeTransferFrom(address, address, uint256, bytes calldata) external;
    function transferFrom(address, address, uint256) external;
    function approve(address, uint256) external;
    function ownerOf(uint256) external view returns (address);
    function balanceOf(address) external view returns (uint256);
    function totalMinted() external view returns (uint64);
    function supportsInterface(bytes4) external view returns (bool);
}

interface IPRBalance {
    function balanceOf(address) external view returns (uint256);
}
