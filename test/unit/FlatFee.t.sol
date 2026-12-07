// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721, IPRBalance} from "../utils/Backed721Setup.sol";
import {DropController} from "../../src/DropController.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";

/// D92–D94 (plan (internal doc)). D92: the whole
/// 0.000777 ETH mint fee goes to the Treasury, no referral, creator or backing slice.
/// D93: no R3 on the mint price, so 1 $ at 100 % backing puts every unit of stock the
/// mint bought into the card. D94: a free drop mints without a swap and with 0 backing.
contract FlatFeeTest is Backed721Setup {
    address alice = makeAddr("alice");
    address constant UNREAD_POOL = address(0xdEaD); // a free mint must not touch any pool

    function setUp() public {
        _setUpStack();
    }

    function test_D92_paidMint_wholeFeeToTreasury_usdc() public whenBuilt {
        usdcT.mint(alice, 2 * PRICE_USDC);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        (, uint256 got) = _usdc(drop, 2, alice, PRICE_USDC);
        vm.stopPrank();
        assertEq(IPRBalance(pr).balanceOf(treasury), 2 * REWARD, "D92: all of the fee");
        assertEq(IPRBalance(pr).balanceOf(creator), 0);
        assertEq(got, 2 * MINT_STOCK, "D92: no fee slice in the stock swap");
        assertEq(redeemer.mintStockOf(drop, 1), uint256(MINT_STOCK) * BACKING_BPS / 10_000, "D93: backing has no R3 slice");
        assertEq(redeemer.creatorStock(drop, address(stock)), 2 * (MINT_STOCK - uint256(MINT_STOCK) * BACKING_BPS / 10_000));
        assertEq(address(minter).balance, 0);
        assertEq(usdcT.balanceOf(address(minter)), 0);
    }

    function test_D92_paidMint_wholeFeeToTreasury_eth() public whenBuilt {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (, uint256 got,,) = _eth(drop, 1, alice, REWARD + 0.5 ether, address(stockPool));
        assertEq(IPRBalance(pr).balanceOf(treasury), REWARD);
        assertEq(got, MINT_STOCK);
        assertEq(address(minter).balance, 0);
        assertEq(wethT.balanceOf(address(minter)), 0);
    }

    /// D93: the default terms (1 $, 100 % backing): the card keeps every unit of stock.
    function test_D93_oneDollar_fullBacking_cardKeepsAll() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 1e6;
        p.backingBps = 10_000;
        address dr = _create(p);
        usdcT.mint(alice, 3e6);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        (, uint256 got) = _usdc(dr, 3, alice, 1e6);
        vm.stopPrank();
        assertGt(got, 0);
        uint256 per = got / 3;
        for (uint256 id = 1; id <= 3; id++) {
            assertEq(redeemer.mintStockOf(dr, id), per);
        }
        assertEq(redeemer.creatorStock(dr, address(stock)), got - 3 * per, "only the rounding remainder");
        assertEq(stock.balanceOf(redeemer.walletOf(creator)), redeemer.booked(creator, address(stock)));
    }

    /// D94: a free drop: the fee alone, all to the Treasury; no swap, no pool read, 0 backing.
    function test_D94_freeMint_noSwap_zeroBacking() public whenBuilt {
        DropController.DropParams memory p = _params();
        p.priceUsdc = 0;
        address dr = _create(p);
        vm.deal(alice, 1 ether);
        vm.startPrank(alice);
        (uint256 id, uint256 got) = _usdcPool(dr, 1, alice, UNREAD_POOL);
        (uint256 id2, uint256 got2, uint256 ethIn,) = _eth(dr, 1, alice, REWARD + 0.5 ether, UNREAD_POOL);
        vm.stopPrank();
        assertEq(got + got2 + ethIn, 0);
        assertEq(alice.balance, 1 ether - 2 * REWARD, "everything above the fee refunded");
        assertEq(I721(dr).ownerOf(id), alice);
        assertEq(I721(dr).ownerOf(id2), alice);
        assertEq(redeemer.mintStockOf(dr, id), 0);
        assertEq(redeemer.creatorStock(dr, address(stock)), 0);
        assertEq(IPRBalance(pr).balanceOf(treasury), 2 * REWARD);
        assertEq(IPRBalance(pr).balanceOf(creator), 0, "D94: no creator share");
        assertEq(redeemer.booked(creator, address(stock)), 0);
    }

    function _create(DropController.DropParams memory p) internal returns (address dr) {
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }

    // The calls in one place, so the D92 (and D99 Legs) signature change touches only these helpers.
    function _usdc(address dr, uint256 q, address to, uint256) internal returns (uint256 first, uint256 got) {
        return _usdcPool(dr, q, to, address(stockPool));
    }

    function _usdcPool(address dr, uint256 q, address to, address pool) internal returns (uint256 first, uint256 got) {
        YolkoMinter.Minted memory m = minter.mintWithUsdc{value: REWARD * q}(dr, q, to, _legs1(pool, 0));
        (first, got) = (m.firstTokenId, _sum(m.stockIn));
    }

    function _eth(address dr, uint256 q, address to, uint256 value, address pool)
        internal
        returns (uint256 first, uint256 got, uint256 ethIn, uint256)
    {
        YolkoMinter.Minted memory m =
            minter.mintWithEth{value: value}(dr, q, to, address(ethPool), _legs1(pool, 0));
        (first, got, ethIn) = (m.firstTokenId, _sum(m.stockIn), m.paid);
    }
}
