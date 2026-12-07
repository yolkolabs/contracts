// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {DropController} from "../../src/DropController.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";

/// The L0 drop's admin surface; D91: none of it exists on the lean drop except
/// setOwner (controller only), so every call reverts.
interface IDropFull {
    function owner() external view returns (address);
    function contractURI() external view returns (string memory);
    function tokenURI(uint256) external view returns (string memory);
    function adminMint(address, uint256) external returns (uint256);
    function setSaleConfiguration(uint104, uint32, uint64, uint64, uint64, uint64, bytes32) external;
    function setFundsRecipient(address payable) external;
    function updateRoyaltyMintSchedule(uint32) external;
    function grantRole(bytes32, address) external;
    function setOwner(address) external;
    function finalizeOpenEdition() external;
    function setMetadataRenderer(address, bytes memory) external;
    function callMetadataRenderer(bytes memory) external returns (bytes memory);
    function upgradeTo(address) external;
    function mintWithRewards(address, uint256, string calldata, address) external payable returns (uint256);
    function purchase(uint256) external payable returns (uint256);
}

interface IDropRenderer {
    function updateMetadataBase(address target, string memory baseUri, string memory newContractUri) external;
}

/// Faz 2b madde 0b / A18 / D69 / D91: DropController initializes each drop (an EIP-1167
/// clone of the impl), YolkoMinter is the only minter; creator and third parties cannot
/// change price, window, limit, royalty, metadata or mint free; the drop has no sale.
/// Run: cd contracts && forge test --match-path 'test/unit/DropController*' -vv
contract DropControllerTest is Backed721Setup {
    address holder = makeAddr("holder");
    address other = makeAddr("other");

    function setUp() public {
        _setUpStack();
    }

    // ------------------------------------------------------------ create

    function test_create_wiresEverythingInOneTx() public whenBuilt {
        YolkoDrop dr = YolkoDrop(drop);
        assertEq(keccak256(drop.code), keccak256(deployer.cloneRuntime(controller.impl())), "D91: clone of impl");
        assertEq(dr.controller(), address(controller));
        assertEq(dr.minter(), address(minter), "D69: YolkoMinter is the minter");
        assertEq(dr.redeemer(), address(redeemer));
        assertEq(dr.owner(), creator, "display owner = creator");
        assertEq(dr.maxSupply(), SUPPLY, "D79: hard cap");
        assertEq(dr.royaltyBps(), ROYALTY_BPS);
        assertEq(dr.totalMinted(), 0);
        YolkoMinter.Sale memory sale = minter.saleOf(drop);
        assertEq(sale.priceUsdc, PRICE_USDC, "D70: price in USDC, in YolkoMinter");
        assertEq(sale.creator, creator);
        assertEq(sale.wallet, redeemer.walletOf(creator));
        assertEq(redeemer.collectionOf(drop).priceUsdc, PRICE_USDC);
        assertEq(redeemer.creatorOf(drop), creator);
        assertEq(redeemer.stocksOf(drop).length, 1, "D99: the drop's stocks");
        assertEq(redeemer.stocksOf(drop)[0], address(stock));
        _mint(drop, holder, 1);
        assertEq(redeemer.mintStockOf(drop, 1), MINT_BACKING, "P32: the price's stock times backingBps, no R3");
        assertEq(redeemer.collectionOf(drop).r3Bps, 1000, "D78: royalty R3 10%");
        assertEq(sale.start, 0);
        assertEq(sale.end, block.timestamp + DURATION, "D79: window from create when saleStart is 0");
    }

    function test_create_rejectsRoyaltyOverCap() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.royaltyBps = 1001;
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(DropController.RoyaltyTooHigh.selector, uint16(1001)));
        controller.createDrop(p);
    }

    function test_create_rejectsStockNotAllowlisted() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.stocks = _one(makeAddr("unknown"));
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(Redeemer.StockNotAllowed.selector, p.stocks[0]));
        controller.createDrop(p);
    }

    function test_create_backingRatesValidatedByRedeemer() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.backingBps = 10_001;
        vm.prank(creator);
        vm.expectRevert(Redeemer.BadRate.selector);
        controller.createDrop(p);
    }

    function test_create_endToEnd_mintAndRedeem() public whenBuilt {
        _mint(drop, holder, 1);
        vm.prank(holder);
        I721(drop).safeTransferFrom(holder, address(redeemer), 1);
        assertEq(stock.balanceOf(holder), MINT_BACKING);
    }

    /// D79: no open edition, no supply above one image per token, no open-ended window.
    function test_D79_create_rejectsOpenEditionAndNoWindow() public whenBuilt {
        uint64[3] memory sizes = [uint64(0), SUPPLY + 1, type(uint64).max];
        for (uint256 i; i < 3; i++) {
            DropController.DropParams memory p = _params();
            p.editionSize = sizes[i];
            vm.prank(creator);
            vm.expectRevert(abi.encodeWithSelector(DropController.BadSupply.selector, sizes[i]));
            controller.createDrop(p);
        }
        uint32[2] memory durs = [uint32(0), DURATION + 1];
        for (uint256 i; i < 2; i++) {
            DropController.DropParams memory p = _params();
            p.duration = durs[i];
            vm.prank(creator);
            vm.expectRevert(abi.encodeWithSelector(DropController.BadDuration.selector, durs[i]));
            controller.createDrop(p);
        }
        DropController.DropParams memory q = _params();
        q.editionSize = 1;
        q.duration = 1 hours;
        vm.prank(creator);
        controller.createDrop(q); // the bounds themselves are accepted
    }

    /// D79: a scheduled start counts the window from the start, a past start from create.
    function test_D79_window_countsFromOpen() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.saleStart = uint64(block.timestamp + 1 days);
        p.duration = 2 hours;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        assertEq(minter.saleOf(dr).end, block.timestamp + 1 days + 2 hours);
        p.saleStart = uint64(block.timestamp - 1 days);
        vm.prank(creator);
        dr = controller.createDrop(p);
        assertEq(minter.saleOf(dr).end, block.timestamp + 2 hours);
    }

    /// D79: the cap ends minting before the window does; the remaining ids never exist.
    function test_D79_hardCap_soldOutBeforeWindowEnds() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.editionSize = 3;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        _mint(dr, holder, 3);
        uint256 pay = uint256(PRICE_USDC);
        usdcT.mint(holder, pay);
        vm.deal(holder, 1 ether);
        vm.startPrank(holder);
        usdcT.approve(address(minter), pay);
        vm.expectRevert(YolkoDrop.SoldOut.selector);
        minter.mintWithUsdc{value: REWARD}(dr, 1, holder, _legs());
        vm.stopPrank();
    }

    /// D79: a free drop registers with price 0 and mints for the fee alone.
    function test_D79_freeDrop_createsAndMints() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 0;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        assertEq(minter.saleOf(dr).priceUsdc, 0);
        assertEq(redeemer.collectionOf(dr).priceUsdc, 0);
        vm.deal(holder, 1 ether);
        vm.prank(holder);
        YolkoMinter.Minted memory m = minter.mintWithEth{value: REWARD}(dr, 1, holder, address(ethPool), _legs());
        uint256 id = m.firstTokenId;
        assertEq(_sum(m.stockIn) + m.paid, 0, "D94: no swap");
        assertEq(redeemer.mintStockOf(dr, id), 0, "D94: a free card starts with 0 backing");
    }

    // ------------------------------------------------------------ mint window

    /// A drop with a set window mints only inside it; after the end it only trades
    /// (transfer) and redeems, and no one can reopen the sale (D21, see A18 below).
    function test_saleWindow_mintOnlyInside_thenTradeOnly() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.saleStart = uint64(block.timestamp + 1 hours);
        p.duration = 1 hours;
        uint64 end = p.saleStart + 1 hours;
        vm.prank(creator);
        address dr = controller.createDrop(p);
        bytes memory closed = abi.encodeWithSelector(YolkoMinter.SaleClosed.selector, p.saleStart, end);

        usdcT.mint(holder, 10 * uint256(PRICE_USDC));
        vm.deal(holder, 1 ether);
        vm.startPrank(holder);
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(closed);
        minter.mintWithUsdc{value: REWARD}(dr, 1, holder, _legs());
        vm.stopPrank();

        vm.warp(p.saleStart);
        _mint(dr, holder, 1);

        vm.warp(uint256(end) + 1);
        vm.startPrank(holder);
        usdcT.mint(holder, uint256(PRICE_USDC));
        usdcT.approve(address(minter), type(uint256).max);
        vm.expectRevert(closed);
        minter.mintWithUsdc{value: REWARD}(dr, 1, holder, _legs());
        vm.expectRevert();
        IDropFull(dr).mintWithRewards{value: REWARD}(holder, 1, "", address(0));
        vm.expectRevert();
        IDropFull(dr).purchase{value: REWARD}(1);
        vm.stopPrank();

        vm.prank(holder);
        I721(dr).transferFrom(holder, other, 1);
        assertEq(I721(dr).ownerOf(1), other, "secondary transfer after the window");

        vm.prank(creator);
        vm.expectRevert();
        IDropFull(dr).setSaleConfiguration(uint104(MINT_STOCK), 0, 0, type(uint64).max, 0, 0, bytes32(0));
    }

    // ------------------------------------------------------------ A18: locked sale settings

    function test_a18_lockedForCreatorAndThirdParty() public whenBuilt {
        address[2] memory who = [creator, other];
        IDropFull dr = IDropFull(drop);
        for (uint256 i; i < 2; i++) {
            vm.startPrank(who[i]);
            vm.expectRevert();
            dr.setSaleConfiguration(0, 0, 0, type(uint64).max, 0, 0, bytes32(0));
            vm.expectRevert();
            dr.setFundsRecipient(payable(who[i]));
            vm.expectRevert();
            dr.adminMint(who[i], 1);
            vm.expectRevert();
            dr.updateRoyaltyMintSchedule(2);
            vm.expectRevert();
            dr.grantRole(bytes32(0), who[i]);
            vm.expectRevert();
            dr.setOwner(who[i]);
            vm.expectRevert();
            dr.finalizeOpenEdition();
            vm.expectRevert();
            dr.setMetadataRenderer(who[i], "");
            vm.expectRevert();
            dr.upgradeTo(who[i]);
            vm.stopPrank();
        }
        assertEq(minter.saleOf(drop).priceUsdc, PRICE_USDC, "no YolkoMinter setter exists either");
    }

    // ------------------------------------------------------------ creator surface

    function test_creatorOnly_thirdPartyReverts() public whenBuilt {
        vm.startPrank(other);
        vm.expectRevert(abi.encodeWithSelector(DropController.NotCreator.selector, other));
        controller.setOwner(drop, other);
        vm.stopPrank();
    }

    /// D79: no finalizeOpenEdition (every drop is capped); setOwner is the creator's only call.
    function test_creator_setOwner_capUnchanged() public whenBuilt {
        _mint(drop, holder, 3);
        vm.prank(creator);
        controller.setOwner(drop, other);
        assertEq(IDropFull(drop).owner(), other);
        assertEq(YolkoDrop(drop).maxSupply(), SUPPLY);
        vm.prank(creator);
        vm.expectRevert(YolkoDrop.NotController.selector);
        YolkoDrop(drop).setOwner(creator); // only through the controller
    }

    // ------------------------------------------------------------ metadata lock (D42)

    /// PFP: tokenURI = base + id (premise 10: the L0 renderer's output, extension "").
    function test_tokenURI_isBasePlusId() public whenBuilt {
        _mint(drop, holder, 2);
        assertEq(IDropFull(drop).tokenURI(1), "ipfs://base/1");
        assertEq(IDropFull(drop).tokenURI(2), "ipfs://base/2");
        assertEq(IDropFull(drop).contractURI(), "ipfs://contract");
    }

    /// D42: metadata is fixed at creation. The controller exposes no renderer path.
    // @matrix C-08
    function test_metadataLocked_controllerHasNoRendererPath() public whenBuilt {
        _mint(drop, holder, 1);
        bytes memory upd = abi.encodeCall(IDropRenderer.updateMetadataBase, (drop, "ipfs://new/", "ipfs://c2"));
        vm.startPrank(creator);
        (bool ok1, bytes memory r1) = address(controller).call(
            abi.encodeWithSignature("callMetadataRenderer(address,bytes)", drop, upd)
        );
        (bool ok2, bytes memory r2) = address(controller).call(
            abi.encodeWithSignature("setMetadataRenderer(address,address,bytes)", drop, address(redeemer), "")
        );
        vm.stopPrank();
        // Empty revert data = no such selector in the dispatcher (an access check would carry an error).
        assertFalse(ok1, "callMetadataRenderer gone");
        assertEq(r1.length, 0, "callMetadataRenderer: no selector");
        assertFalse(ok2, "setMetadataRenderer gone");
        assertEq(r2.length, 0, "setMetadataRenderer: no selector");
        assertEq(IDropFull(drop).tokenURI(1), "ipfs://base/1");
        assertEq(IDropFull(drop).contractURI(), "ipfs://contract");
    }

    /// D42: the drop has no renderer and no metadata setter; the creator cannot reach one.
    // @matrix C-08
    function test_metadataLocked_creatorCannotCallRendererDirectly() public whenBuilt {
        _mint(drop, holder, 1);
        // Empty revert data: the drop has no such selector (not an access check).
        vm.prank(creator);
        vm.expectRevert(bytes(""));
        IDropFull(drop).setMetadataRenderer(address(redeemer), "");
        vm.prank(creator);
        vm.expectRevert(bytes(""));
        IDropFull(drop).callMetadataRenderer("");
        assertEq(IDropFull(drop).tokenURI(1), "ipfs://base/1");
        assertEq(IDropFull(drop).contractURI(), "ipfs://contract");
    }
}
