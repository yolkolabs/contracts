// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Backed721Setup} from "../utils/Backed721Setup.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {DropController, IYolkoMinterConfig} from "../../src/DropController.sol";
import {MockUSDC} from "../utils/MockTokens.sol";
import {HolderToken, SpiritLike} from "../unit/HolderGate.t.sol";

/// Holder gate plan F1 (K1/K15/K16): random walks of Spirit transfers, ERC20 moves, claims and
/// mints on one drop with BOTH slots (access = an ERC20 threshold, bonus = +1 per Spirit).
/// Ghosts book what really happened; the invariants:
///  - a (drop, tokenId) bonus is claimed at most once, however often the Spirit changes hands;
///  - `bonusOf` equals the ghost sum of successful claims x extra, nothing else credits it;
///  - `mintedTo` equals the ghost mints and never exceeds saleMax + bonusOf;
///  - no mint ever succeeded for a recipient below the access threshold at that moment.
contract HolderHandler is Test {
    YolkoMinter immutable m;
    MockUSDC immutable usdc;
    HolderToken immutable erc20;
    SpiritLike immutable spirit;
    address immutable drop;
    address immutable stockPool;
    uint256 immutable threshold;
    uint8 public constant SPIRITS = 6;
    address[3] public actors;

    mapping(uint256 => uint256) public claimTimes; // tokenId => successful claims on `drop`
    mapping(address => uint256) public ghostBonus;
    mapping(address => uint256) public ghostMinted;
    uint256 public mintedWithoutAccess; // must stay 0
    uint256 public claimsOk;
    uint256 public mintsOk;
    uint256 public accessRefused; // NotHolder reverts: the walk really crosses the threshold

    constructor(
        YolkoMinter m_,
        MockUSDC u_,
        HolderToken t_,
        SpiritLike s_,
        address d_,
        address sp,
        uint256 thr
    ) {
        (m, usdc, erc20, spirit, drop, stockPool, threshold) = (m_, u_, t_, s_, d_, sp, thr);
        for (uint256 i; i < 3; i++) {
            actors[i] = makeAddr(string.concat("h", vm.toString(i)));
        }
        u_.approve(address(m_), type(uint256).max);
        t_.mint(actors[0], thr * 2);
        t_.mint(actors[1], thr);
        for (uint256 id = 1; id <= SPIRITS; id++) {
            s_.mint(actors[(id - 1) % 3], id);
        }
    }

    function _legs() internal view returns (YolkoMinter.Legs memory l) {
        l.pools = new address[](1);
        l.pools[0] = stockPool;
        l.minStockOutPerToken = new uint256[](1);
    }

    function transferSpirit(uint256 idSeed, uint256 toSeed) external {
        uint256 id = bound(idSeed, 1, SPIRITS);
        address from = spirit.ownerOf(id);
        vm.prank(from);
        spirit.transferFrom(from, actors[toSeed % 3], id);
    }

    function moveErc20(uint256 fromSeed, uint256 toSeed, uint256 amt) external {
        address from = actors[fromSeed % 3];
        uint256 bal = erc20.balanceOf(from);
        if (bal == 0) return;
        amt = bound(amt, 1, bal);
        vm.prank(from);
        erc20.transfer(actors[toSeed % 3], amt);
    }

    function claim(uint256 actorSeed, uint256 idSeed, uint256 idSeed2) external {
        address a = actors[actorSeed % 3];
        uint256[] memory ids = new uint256[](2);
        ids[0] = bound(idSeed, 1, SPIRITS);
        ids[1] = bound(idSeed2, 1, SPIRITS);
        vm.prank(a);
        try m.claimBonus(drop, ids) {
            // both ids were fresh and owned by `a` (a duplicate inside one call reverts as a whole)
            for (uint256 i; i < 2; i++) {
                claimTimes[ids[i]]++;
            }
            ghostBonus[a] += 2;
            claimsOk++;
        } catch {}
    }

    function claimOne(uint256 actorSeed, uint256 idSeed) external {
        address a = actors[actorSeed % 3];
        uint256[] memory ids = new uint256[](1);
        ids[0] = bound(idSeed, 1, SPIRITS);
        vm.prank(a);
        try m.claimBonus(drop, ids) {
            claimTimes[ids[0]]++;
            ghostBonus[a] += 1;
            claimsOk++;
        } catch {}
    }

    function mint(uint256 toSeed, uint256 q) external {
        address to = actors[toSeed % 3];
        q = bound(q, 1, 3);
        uint256 holds = erc20.balanceOf(to);
        usdc.mint(address(this), uint256(m.saleOf(drop).priceUsdc) * q);
        vm.deal(address(this), address(this).balance + m.MINT_FEE() * q);
        try m.mintWithUsdc{value: m.MINT_FEE() * q}(drop, q, to, _legs()) {
            if (holds < threshold) mintedWithoutAccess++;
            ghostMinted[to] += q;
            mintsOk++;
        } catch (bytes memory err) {
            if (bytes4(err) == YolkoMinter.NotHolder.selector) accessRefused++;
        }
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    receive() external payable {}
}

contract HolderGateInvariantTest is Backed721Setup {
    HolderHandler h;
    address gdrop;
    HolderToken erc20;
    SpiritLike spirit;
    uint256 constant THRESHOLD = 100e6;
    uint32 constant SALE_MAX = 3;
    uint64 constant T0 = 1_900_000_000;

    function setUp() public {
        _setUpStack();
        vm.warp(T0);
        erc20 = new HolderToken(6);
        spirit = new SpiritLike();
        DropController.DropParams memory p = _params();
        p.maxPerAddress = SALE_MAX;
        IYolkoMinterConfig.Rules memory r;
        r.accessToken = address(erc20);
        r.accessKind = 1;
        r.accessThreshold = THRESHOLD;
        r.bonusToken = address(spirit);
        r.bonusExtra = 1;
        vm.prank(creator);
        gdrop = controller.createDropWithGate(p, r);
        deployer.verifyDrop(stack, gdrop);
        h = new HolderHandler(minter, usdcT, erc20, spirit, gdrop, address(stockPool), THRESHOLD);
        targetContract(address(h));
    }

    function invariant_bonusOncePerTokenId() public view {
        for (uint256 id = 1; id <= h.SPIRITS(); id++) {
            assertLe(h.claimTimes(id), 1, "a tokenId's bonus is claimed once per drop");
            assertEq(minter.bonusUsed(gdrop, id), h.claimTimes(id) == 1, "flag matches ghost");
        }
    }

    function invariant_capsAndCounters() public view {
        for (uint256 i; i < 3; i++) {
            address a = h.actors(i);
            assertEq(minter.bonusOf(gdrop, a), h.ghostBonus(a), "bonusOf = claims x extra");
            assertEq(minter.mintedTo(gdrop, a), h.ghostMinted(a), "one counter");
            assertLe(minter.mintedTo(gdrop, a), SALE_MAX + minter.bonusOf(gdrop, a), "cap = base + bonus");
        }
        assertEq(h.mintedWithoutAccess(), 0, "no mint below the access threshold");
    }

    /// The walk must exercise the paths it claims to guard (a vacuous pass proves nothing).
    function afterInvariant() public view {
        assertGt(h.claimsOk(), 0, "no claim landed");
        assertGt(h.mintsOk(), 0, "no mint landed");
        assertGt(h.accessRefused(), 0, "the access threshold was never crossed");
    }
}
