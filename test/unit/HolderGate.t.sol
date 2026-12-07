// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Backed721Setup} from "../utils/Backed721Setup.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {DropController, IYolkoMinterConfig} from "../../src/DropController.sol";

/// Holder gate plan ((internal doc)) F1, K1/K15-K17.
/// Two optional slots, fixed at create (`createDropWithGate`), never changed afterwards:
///  - access: balanceOf(to) >= threshold on an ERC20 or ERC721 (K16: instant balance), else NotHolder;
///  - bonus: an ERC721, +extra mints per tokenId, once per (drop, tokenId) (K1).
/// The creator-chosen tokens are untrusted: every read is a gas-capped staticcall, any failure means
/// "not a holder", and a failing token blocks nothing but its own drop.
contract HolderToken is ERC20 {
    uint8 internal immutable DEC;

    constructor(uint8 dec) ERC20("Holder", "HLD") {
        DEC = dec;
    }

    function decimals() public view override returns (uint8) {
        return DEC;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract SpiritLike is ERC721 {
    /// Like SpiritProfiles: a plain ERC721 with totalSupply (ids 0..totalSupply-1 when minted in order).
    uint256 public totalSupply;

    constructor() ERC721("Spirit", "SPIRIT") {}

    function mint(address to, uint256 id) external {
        _mint(to, id);
        totalSupply++;
    }

    /// SDK fork test helper: `n` ids starting at `from`, to one owner.
    function mintRange(address to, uint256 from, uint256 n) external {
        for (uint256 i; i < n; i++) {
            _mint(to, from + i);
        }
        totalSupply += n;
    }
}

/// An ERC20/ERC721 look-alike that misbehaves on purpose (mode set by the test).
contract EvilToken {
    enum Mode {
        Good, // answers 0: a well-behaved token at create, so setRules accepts it
        Revert,
        Short,
        BurnGas,
        Reenter,
        Huge
    }

    Mode public mode;
    address public target;

    function set(Mode m, address t) external {
        mode = m;
        target = t;
    }

    function supportsInterface(bytes4) external pure returns (bool) {
        return true;
    }

    function balanceOf(address) external view returns (uint256) {
        return _misbehave();
    }

    function ownerOf(uint256) external view returns (address) {
        return address(uint160(_misbehave()));
    }

    function _misbehave() internal view returns (uint256) {
        if (mode == Mode.Good) return 0;
        if (mode == Mode.Revert) revert("evil");
        if (mode == Mode.Short) {
            assembly {
                return(0, 8)
            }
        }
        if (mode == Mode.BurnGas) {
            uint256 i;
            while (true) {
                i++;
            }
        }
        if (mode == Mode.Reenter) {
            // a staticcall frame cannot write: this must fail, and the gate must read it as "not a holder"
            (bool ok,) = target.staticcall(abi.encodeWithSignature("claimBonus(address,uint256[])", address(this), new uint256[](0)));
            ok;
            return 0;
        }
        assembly {
            return(0, 1000000) // a million bytes of returndata; only the first word may be read
        }
    }
}

contract HolderGateTest is Backed721Setup {
    uint64 constant T0 = 1_900_000_000;
    uint32 constant SALE_MAX = 2;

    HolderToken erc20; // 6 decimals
    SpiritLike spirit;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        _setUpStack();
        vm.warp(T0);
        erc20 = new HolderToken(6);
        spirit = new SpiritLike();
    }

    // ------------------------------------------------------------ helpers

    function _rules(address accessToken, uint8 kind, uint256 threshold, address bonusToken, uint32 extra)
        internal
        pure
        returns (IYolkoMinterConfig.Rules memory r)
    {
        r.accessToken = accessToken;
        r.accessKind = kind;
        r.accessThreshold = threshold;
        r.bonusToken = bonusToken;
        r.bonusExtra = extra;
    }

    function _gated(IYolkoMinterConfig.Rules memory r, uint32 saleMax, uint64 start) internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.maxPerAddress = saleMax;
        p.saleStart = start;
        vm.prank(creator);
        dr = controller.createDropWithGate(p, r);
        deployer.verifyDrop(stack, dr);
    }

    function _bonusDrop() internal returns (address) {
        return _gated(_rules(address(0), 0, 0, address(spirit), 1), SALE_MAX, 0);
    }

    function _mintOk(address dr, address to, uint256 q) internal {
        _mint(dr, to, q);
    }

    function _expectMintRevert(address dr, address to, uint256 q, bytes memory err) internal {
        uint256 pay = uint256(minter.saleOf(dr).priceUsdc) * q;
        usdcT.mint(to, pay);
        vm.deal(to, to.balance + REWARD * q);
        vm.startPrank(to);
        usdcT.approve(address(minter), pay);
        vm.expectRevert(err);
        minter.mintWithUsdc{value: REWARD * q}(dr, q, to, _legs());
        vm.stopPrank();
    }

    // ------------------------------------------------------------ compatibility

    /// The skill, SDK and web pin `createDrop` by selector (0x20c12525); the gate rides on a new function.
    function test_createDrop_selectorUnchanged() public pure {
        assertEq(DropController.createDrop.selector, bytes4(0x20c12525));
    }

    function test_plainDrop_hasNoRules() public view {
        YolkoMinter.Rules memory r = minter.rulesOf(drop);
        assertEq(r.accessToken, address(0));
        assertEq(r.bonusToken, address(0));
        assertEq(r.bonusExtra, 0);
    }

    function test_plainDrop_claimBonus_reverts() public {
        uint256[] memory ids = new uint256[](1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NoBonus.selector, drop));
        minter.claimBonus(drop, ids);
    }

    // ------------------------------------------------------------ validation at create (K17)

    function test_create_bothSlotsEmpty_reverts() public {
        DropController.DropParams memory p = _params();
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(0), 0, 0, address(0), 0));
    }

    function test_create_badAccess_reverts() public {
        DropController.DropParams memory p = _params();
        vm.startPrank(creator);
        // threshold 0
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(erc20), 1, 0, address(0), 0));
        // kind outside 1..2
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(erc20), 0, 1, address(0), 0));
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(erc20), 3, 1, address(0), 0));
        // an EOA is not a token
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(alice, 1, 1, address(0), 0));
        // ERC721 kind on a contract that does not say ERC721 (an ERC20 has no supportsInterface)
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(erc20), 2, 1, address(0), 0));
        // ERC20 kind on a contract with no balanceOf
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(minter), 1, 1, address(0), 0));
        vm.stopPrank();
    }

    /// A token whose balanceOf already fails at create is refused, not stored (K17: the rule is for good).
    function test_create_brokenBalanceOf_reverts() public {
        EvilToken e = new EvilToken();
        e.set(EvilToken.Mode.Revert, address(minter));
        DropController.DropParams memory p = _params();
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(e), 1, 1, address(0), 0));
    }

    function test_create_badBonus_reverts() public {
        DropController.DropParams memory p = _params();
        p.maxPerAddress = SALE_MAX;
        vm.startPrank(creator);
        // extra 0 with a token
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(0), 0, 0, address(spirit), 0));
        // extra without a token
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(0), 0, 0, address(0), 1));
        // not an ERC721
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(0), 0, 0, address(erc20), 1));
        // EOA
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(0), 0, 0, alice, 1));
        // an unlimited sale has no cap to raise
        p.maxPerAddress = 0;
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropWithGate(p, _rules(address(0), 0, 0, address(spirit), 1));
        vm.stopPrank();
    }

    function test_setRules_onlyController_andOnce() public {
        address d = _bonusDrop();
        YolkoMinter.Rules memory r = YolkoMinter.Rules(address(0), 0, 1, address(spirit), 0);
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotController.selector, creator));
        minter.setRules(d, r);
        vm.prank(address(controller));
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.RulesAlreadySet.selector, d));
        minter.setRules(d, r);
    }

    function test_rulesOf_readsBack() public {
        address d = _gated(_rules(address(erc20), 1, 100e6, address(spirit), 3), SALE_MAX, 0);
        YolkoMinter.Rules memory r = minter.rulesOf(d);
        assertEq(r.accessToken, address(erc20));
        assertEq(uint256(r.accessKind), 1);
        assertEq(r.accessThreshold, 100e6);
        assertEq(r.bonusToken, address(spirit));
        assertEq(uint256(r.bonusExtra), 3);
    }

    // ------------------------------------------------------------ bonus (K1)

    function test_bonus_withoutClaim_isPlainLimit() public {
        address d = _bonusDrop();
        _mintOk(d, alice, 2);
        _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 3, SALE_MAX));
    }

    function test_bonus_claim_raisesCap_byExtra() public {
        address d = _bonusDrop();
        spirit.mint(alice, 7);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7;
        vm.expectEmit(true, true, false, true, address(minter));
        emit YolkoMinter.BonusClaimed(d, alice, address(spirit), 7, 1);
        vm.prank(alice);
        minter.claimBonus(d, ids);
        assertEq(minter.bonusOf(d, alice), 1);
        assertTrue(minter.bonusUsed(d, 7));
        _mintOk(d, alice, 3);
        _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 4, SALE_MAX + 1));
    }

    function test_bonus_sameTokenId_onlyOncePerDrop_evenAfterTransfer() public {
        address d = _bonusDrop();
        spirit.mint(alice, 7);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7;
        vm.prank(alice);
        minter.claimBonus(d, ids);
        // the Spirit moves on: the next holder gets nothing more from this drop
        vm.prank(alice);
        spirit.transferFrom(alice, bob, 7);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BonusUsed.selector, d, 7));
        minter.claimBonus(d, ids);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BonusUsed.selector, d, 7));
        minter.claimBonus(d, ids);
        // another drop counts it separately
        address d2 = _bonusDrop();
        vm.prank(bob);
        minter.claimBonus(d2, ids);
        assertEq(minter.bonusOf(d2, bob), 1);
        assertEq(minter.bonusOf(d, bob), 0);
    }

    function test_bonus_notTheOwner_reverts() public {
        address d = _bonusDrop();
        spirit.mint(alice, 7);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7;
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotTokenOwner.selector, d, 7));
        minter.claimBonus(d, ids);
        // a token that does not exist reads as "not the owner" too
        ids[0] = 99;
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotTokenOwner.selector, d, 99));
        minter.claimBonus(d, ids);
    }

    function test_bonus_severalIds_add_up_andBatchIsAtomic() public {
        address d = _gated(_rules(address(0), 0, 0, address(spirit), 2), SALE_MAX, 0);
        spirit.mint(alice, 1);
        spirit.mint(alice, 2);
        spirit.mint(bob, 3);
        uint256[] memory ids = new uint256[](2);
        ids[0] = 1;
        ids[1] = 2;
        vm.prank(alice);
        minter.claimBonus(d, ids);
        assertEq(minter.bonusOf(d, alice), 4);
        // one id that is not hers undoes the whole batch
        uint256[] memory bad = new uint256[](2);
        bad[0] = 3;
        bad[1] = 1;
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.BonusUsed.selector, d, 1));
        minter.claimBonus(d, bad);
        assertEq(minter.bonusOf(d, bob), 0);
        assertFalse(minter.bonusUsed(d, 3));
    }

    function test_bonus_emptyAndOversizedBatch_reverts() public {
        address d = _bonusDrop();
        vm.prank(alice);
        vm.expectRevert(YolkoMinter.BadArrays.selector);
        minter.claimBonus(d, new uint256[](0));
        vm.prank(alice);
        vm.expectRevert(YolkoMinter.BadArrays.selector);
        minter.claimBonus(d, new uint256[](51));
    }

    function test_bonus_afterSaleEnd_reverts() public {
        address d = _bonusDrop();
        spirit.mint(alice, 7);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7;
        vm.warp(minter.saleOf(d).end);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.SaleClosed.selector, minter.saleOf(d).start, minter.saleOf(d).end));
        minter.claimBonus(d, ids);
    }

    /// Fuzz: after k claims the wallet can mint exactly SALE_MAX + k * extra, one more reverts.
    function testFuzz_bonus_capIsBaseplusClaims(uint8 kRaw, uint8 extraRaw) public {
        uint256 k = bound(kRaw, 0, 5);
        uint32 extra = uint32(bound(extraRaw, 1, 4));
        address d = _gated(_rules(address(0), 0, 0, address(spirit), extra), SALE_MAX, 0);
        uint256[] memory ids = new uint256[](k);
        for (uint256 i; i < k; i++) {
            spirit.mint(alice, 100 + i);
            ids[i] = 100 + i;
        }
        if (k > 0) {
            vm.prank(alice);
            minter.claimBonus(d, ids);
        }
        uint256 cap = SALE_MAX + k * extra;
        _mintOk(d, alice, cap);
        assertEq(minter.mintedTo(d, alice), cap);
        _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, cap + 1, cap));
    }

    // ------------------------------------------------------------ access (K15/K16)

    function test_access_erc20_threshold_exactAndBelow() public {
        address d = _gated(_rules(address(erc20), 1, 100e6, address(0), 0), SALE_MAX, 0);
        erc20.mint(alice, 100e6 - 1);
        _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.NotHolder.selector, address(erc20), 100e6));
        erc20.mint(alice, 1);
        _mintOk(d, alice, 1);
        // a wallet with none
        _expectMintRevert(d, bob, 1, abi.encodeWithSelector(YolkoMinter.NotHolder.selector, address(erc20), 100e6));
    }

    function test_access_erc20_otherDecimals_rawUnits() public {
        HolderToken t18 = new HolderToken(18);
        address d = _gated(_rules(address(t18), 1, 1e18, address(0), 0), SALE_MAX, 0);
        t18.mint(alice, 1e18 - 1);
        _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.NotHolder.selector, address(t18), 1e18));
        t18.mint(alice, 1);
        _mintOk(d, alice, 1);
    }

    function test_access_erc721_minCount() public {
        address d = _gated(_rules(address(spirit), 2, 2, address(0), 0), SALE_MAX, 0);
        spirit.mint(alice, 1);
        _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.NotHolder.selector, address(spirit), 2));
        spirit.mint(alice, 2);
        _mintOk(d, alice, 1);
    }

    /// The check is on the recipient `to`, not on the payer.
    function test_access_checksRecipient_notPayer() public {
        address d = _gated(_rules(address(erc20), 1, 1, address(0), 0), SALE_MAX, 0);
        erc20.mint(alice, 1); // the payer holds, the recipient does not
        uint256 pay = uint256(minter.saleOf(d).priceUsdc);
        usdcT.mint(alice, pay);
        vm.deal(alice, REWARD);
        vm.startPrank(alice);
        usdcT.approve(address(minter), pay);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotHolder.selector, address(erc20), 1));
        minter.mintWithUsdc{value: REWARD}(d, 1, bob, _legs());
        vm.stopPrank();
    }

    /// Genesis shape: Yolko ERC20 for access, Spirit for the +1.
    function test_genesisShape_accessAndBonus_independent() public {
        address d = _gated(_rules(address(erc20), 1, 10e6, address(spirit), 1), SALE_MAX, 0);
        erc20.mint(alice, 10e6);
        spirit.mint(alice, 1);
        spirit.mint(bob, 2); // bob holds a Spirit but not the ERC20
        uint256[] memory a = new uint256[](1);
        a[0] = 1;
        uint256[] memory b = new uint256[](1);
        b[0] = 2;
        vm.prank(alice);
        minter.claimBonus(d, a);
        vm.prank(bob);
        minter.claimBonus(d, b); // claiming is not gated by the access slot
        _mintOk(d, alice, SALE_MAX + 1);
        _expectMintRevert(d, bob, 1, abi.encodeWithSelector(YolkoMinter.NotHolder.selector, address(erc20), 10e6));
    }

    // ------------------------------------------------------------ hostile tokens

    function _evilAccessDrop(EvilToken.Mode m) internal returns (address d, EvilToken e) {
        e = new EvilToken();
        d = _gated(_rules(address(e), 1, 1, address(0), 0), SALE_MAX, 0); // create-time validation reads balanceOf
        e.set(m, address(minter)); // the token turns hostile after the drop exists
    }

    function test_evil_access_everyMode_isNotHolder_andOtherDropsAreUnaffected() public {
        EvilToken.Mode[5] memory modes = [
            EvilToken.Mode.Revert, EvilToken.Mode.Short, EvilToken.Mode.BurnGas, EvilToken.Mode.Reenter, EvilToken.Mode.Huge
        ];
        for (uint256 i; i < modes.length; i++) {
            (address d, EvilToken e) = _evilAccessDrop(modes[i]);
            uint256 g0 = gasleft();
            _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.NotHolder.selector, address(e), 1));
            // the capped staticcall bounds what a token can burn (the whole mint fits well under 1M)
            assertLt(g0 - gasleft(), 1_000_000, "gas bounded");
        }
        _mintOk(_newDrop(creator), alice, 1); // a plain drop still mints (the setUp drop's window closed at the warp)
    }

    function test_evil_bonus_ownerOf_everyMode_isNotOwner() public {
        EvilToken.Mode[5] memory modes = [
            EvilToken.Mode.Revert, EvilToken.Mode.Short, EvilToken.Mode.BurnGas, EvilToken.Mode.Reenter, EvilToken.Mode.Huge
        ];
        for (uint256 i; i < modes.length; i++) {
            EvilToken e = new EvilToken();
            e.set(modes[i], address(minter));
            address d = _gated(_rules(address(0), 0, 0, address(e), 1), SALE_MAX, 0);
            uint256[] memory ids = new uint256[](1);
            ids[0] = 1;
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotTokenOwner.selector, d, 1));
            minter.claimBonus(d, ids);
            assertEq(minter.bonusOf(d, alice), 0);
            assertFalse(minter.bonusUsed(d, 1));
        }
    }

    // ------------------------------------------------------------ gate (signer pass) x bonus

    /// CR-41 / D102: inside the signer-pass window the gate limit is the only bound on a nonce-less
    /// pass, so a claimed bonus does not lift it; once the window ends the sale cap + bonus applies.
    function test_gatePass_bonusLiftsSaleCapOnly_windowLimitStaysHard() public {
        uint64 start = T0 + 100;
        address d = _gated(_rules(address(0), 0, 0, address(spirit), 1), 4, start);
        (address signer, uint256 key) = makeAddrAndKey("gate-signer");
        vm.prank(creator);
        minter.setGate(d, signer, start + 1_000, 2);
        spirit.mint(alice, 1);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        vm.prank(alice);
        minter.claimBonus(d, ids);
        vm.warp(start);
        YolkoMinter.MintPass memory ps = _pass(d, alice, start + 60, key);
        // window limit 2 holds although alice claimed a bonus
        usdcT.mint(alice, PRICE_USDC * 3);
        vm.deal(alice, REWARD * 3);
        vm.prank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 3, 2));
        minter.mintWithUsdcPass{value: REWARD * 3}(d, 3, alice, _legs(), ps);
        _passMint(d, alice, 2, ps);
        // after the window the sale cap 4 + bonus 1 applies (2 already minted, 3 more)
        vm.warp(start + 1_000);
        _mintOk(d, alice, 3);
        assertEq(minter.mintedTo(d, alice), 5);
        _expectMintRevert(d, alice, 1, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 6, 5));
    }

    function _pass(address d, address to, uint256 deadline, uint256 key)
        internal
        view
        returns (YolkoMinter.MintPass memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, minter.mintPassDigest(d, to, deadline));
        return YolkoMinter.MintPass(deadline, abi.encodePacked(r, s, v));
    }

    function _passMint(address d, address who, uint256 q, YolkoMinter.MintPass memory ps) internal {
        usdcT.mint(who, PRICE_USDC * q);
        vm.deal(who, who.balance + REWARD * q);
        vm.startPrank(who);
        usdcT.approve(address(minter), type(uint256).max);
        minter.mintWithUsdcPass{value: REWARD * q}(d, q, who, _legs(), ps);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ fee waiver (D101) x bonus

    function test_feeWaived_bonusMint_paysNoFee() public {
        vm.prank(treasury);
        minter.setFeeWaiver(creator, true);
        DropController.DropParams memory p = _params();
        p.maxPerAddress = SALE_MAX;
        p.noMintFee = true;
        vm.prank(creator);
        address d = controller.createDropWithGate(p, _rules(address(0), 0, 0, address(spirit), 1));
        spirit.mint(alice, 1);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        vm.prank(alice);
        minter.claimBonus(d, ids);
        usdcT.mint(alice, PRICE_USDC * 3);
        vm.startPrank(alice);
        usdcT.approve(address(minter), type(uint256).max);
        minter.mintWithUsdc{value: 0}(d, 3, alice, _legs());
        vm.stopPrank();
        assertEq(minter.mintedTo(d, alice), 3);
    }

    // ------------------------------------------------------------ storage (SDK phantom Sale slot)

    /// The new state is appended after every earlier slot: Sale still sits at keccak(drop, 2).
    function test_storage_salesSlotStillTwo() public view {
        YolkoMinter.Sale memory s = minter.saleOf(drop);
        bytes32 base = keccak256(abi.encode(drop, uint256(2)));
        uint256 w0 = uint256(vm.load(address(minter), base));
        assertEq(w0, uint256(s.priceUsdc) | (uint256(s.start) << 128) | (uint256(s.end) << 192));
    }

    /// The SDK simulates a mint before its claimBonus is mined by writing bonusOf[drop][to] itself
    /// (the Yolko source repository `bonusOfSlot`: keccak(to . keccak(drop . 9))): the layout is pinned here.
    function test_storage_bonusOfSlotNine_matchesSdkFormula() public {
        address d = _bonusDrop();
        spirit.mint(alice, 7);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7;
        vm.prank(alice);
        minter.claimBonus(d, ids);
        bytes32 inner = keccak256(abi.encode(d, uint256(9)));
        bytes32 slot = keccak256(abi.encode(alice, inner));
        assertEq(uint256(vm.load(address(minter), slot)), 1);
    }
}
