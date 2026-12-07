// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Backed721Setup, I721} from "../utils/Backed721Setup.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {DropController} from "../../src/DropController.sol";

/// Waitlist GTM plan ((internal doc)) Faz 2, K7/K8:
/// an optional per-drop EIP-712 mint pass. While the gate is open (signer set,
/// now < until) the three plain entries revert `Gated()`; the pass entries need a pass
/// signed by `gate.signer` for (drop, to, deadline), and one counter (`mintedTo`) holds
/// both limits: <= gate.maxPerAddress inside the window, <= sale.maxPerAddress always.
contract YolkoMinterGateTest is Backed721Setup {
    // The shared parity vector (the Yolko source repository asserts the same hex).
    uint256 constant VEC_CHAIN = 8453;
    address constant VEC_MINTER = 0x1111111111111111111111111111111111111111;
    address constant VEC_DROP = 0x2222222222222222222222222222222222222222;
    address constant VEC_TO = 0x3333333333333333333333333333333333333333;
    uint256 constant VEC_DEADLINE = 1_900_000_600;
    bytes32 constant VEC_DIGEST = 0x33d7c4eb97468e3425f6d88ec895301fdc5c73560302aea5467dd318ba186d40;

    bytes32 constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 constant PASS_TYPEHASH = keccak256("MintPass(address drop,address to,uint256 deadline)");

    uint64 constant T0 = 1_900_000_000;
    uint64 constant START = T0 + 100;
    uint64 constant UNTIL = T0 + 1_000;
    uint64 constant END = T0 + 10_000;
    uint32 constant WINDOW_MAX = 2;
    uint32 constant SALE_MAX = 5;

    address signer;
    uint256 signerKey;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address gdrop;

    function setUp() public {
        _setUpStack();
        (signer, signerKey) = makeAddrAndKey("gate-signer");
        vm.warp(T0);
        gdrop = _dropWith(START, END, SALE_MAX);
        vm.prank(creator);
        minter.setGate(gdrop, signer, UNTIL, WINDOW_MAX);
    }

    // ------------------------------------------------------------ storage layout (SDK quoteCreate)

    /// the Yolko source repository SALES_SLOT: quoteCreate writes a phantom Sale at
    /// keccak256(drop, SALES_SLOT). EIP712's _nameFallback/_versionFallback come first.
    uint256 constant SDK_SALES_SLOT = 2;

    function test_salesSlot_matchesSdk() public view {
        YolkoMinter.Sale memory s = minter.saleOf(gdrop);
        bytes32 base = keccak256(abi.encode(gdrop, SDK_SALES_SLOT));
        uint256 w0 = uint256(vm.load(address(minter), base));
        assertEq(w0, uint256(s.priceUsdc) | (uint256(s.start) << 128) | (uint256(s.end) << 192), "word 0");
        uint256 w1 = uint256(vm.load(address(minter), bytes32(uint256(base) + 1)));
        // D99: Sale has no stock field; creator packs next to maxPerAddress, wallet is word 2.
        // D101: feeWaived is the byte after creator (bit 192) in word 1.
        assertEq(
            w1,
            uint256(s.maxPerAddress) | (uint256(uint160(s.creator)) << 32) | (uint256(s.feeWaived ? 1 : 0) << 192),
            "word 1"
        );
        assertEq(address(uint160(uint256(vm.load(address(minter), bytes32(uint256(base) + 2))))), s.wallet, "word 2");
    }

    // ------------------------------------------------------------ digest

    function test_digest_matchesIndependentEip712() public view {
        bytes32 domain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("YolkoMinter"), keccak256("1"), block.chainid, address(minter))
        );
        bytes32 want =
            keccak256(abi.encodePacked("\x19\x01", domain, keccak256(abi.encode(PASS_TYPEHASH, gdrop, alice, uint256(7)))));
        assertEq(minter.mintPassDigest(gdrop, alice, 7), want);
    }

    /// Fixed vector for the SDK twin: the same formula, fixed chain/minter/drop/to/deadline.
    function test_digest_parityVector() public pure {
        bytes32 domain =
            keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("YolkoMinter"), keccak256("1"), VEC_CHAIN, VEC_MINTER));
        bytes32 d = keccak256(
            abi.encodePacked("\x19\x01", domain, keccak256(abi.encode(PASS_TYPEHASH, VEC_DROP, VEC_TO, VEC_DEADLINE)))
        );
        assertEq(d, VEC_DIGEST);
    }

    // ------------------------------------------------------------ the gate closes the plain entries

    function test_gated_plainEntries_revert() public {
        vm.warp(START);
        _fund(alice, 1);
        vm.deal(alice, 2 ether);
        vm.startPrank(alice);
        vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithUsdc{value: REWARD}(gdrop, 1, alice, _legs());
        YolkoMinter.Permit memory p;
        vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithUsdcPermit{value: REWARD}(gdrop, 1, alice, _legs(), p);
        vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithEth{value: REWARD + 1 ether}(gdrop, 1, alice, address(ethPool), _legs());
        vm.stopPrank();
    }

    function test_gated_passMint_usdc_eth_permit() public {
        vm.warp(START);
        _passMintUsdc(gdrop, alice, alice, 1, _pass(gdrop, alice, START + 60, signerKey));
        assertEq(I721(gdrop).ownerOf(1), alice);
        // ETH pass entry
        YolkoMinter.MintPass memory ps = _pass(gdrop, bob, START + 60, signerKey);
        vm.deal(bob, 10 ether);
        vm.prank(bob);
        minter.mintWithEthPass{value: REWARD + 1 ether}(
            gdrop, 1, bob, address(ethPool), _legs(), ps
        );
        assertEq(I721(gdrop).ownerOf(2), bob);
        // Permit pass entry (approve already given; the permit is ignored when it fails, R-7)
        usdcT.mint(bob, PRICE_USDC);
        vm.startPrank(bob);
        usdcT.approve(address(minter), PRICE_USDC);
        YolkoMinter.Permit memory p;
        minter.mintWithUsdcPermitPass{value: REWARD}(gdrop, 1, bob, _legs(), p, ps);
        vm.stopPrank();
        assertEq(minter.mintedTo(gdrop, bob), 2);
    }

    function test_badPasses_revert() public {
        vm.warp(START);
        (, uint256 otherKey) = makeAddrAndKey("not-the-signer");
        _expectPassRevert(alice, alice, _pass(gdrop, alice, START + 60, otherKey), YolkoMinter.BadPass.selector);
        // a pass for bob does not mint to alice
        _expectPassRevert(alice, alice, _pass(gdrop, bob, START + 60, signerKey), YolkoMinter.BadPass.selector);
        // a pass for another drop
        _expectPassRevert(alice, alice, _pass(drop, alice, START + 60, signerKey), YolkoMinter.BadPass.selector);
        // garbage signature
        _expectPassRevert(alice, alice, YolkoMinter.MintPass(START + 60, hex"1234"), YolkoMinter.BadPass.selector);
        // expired: deadline < now
        YolkoMinter.MintPass memory old = _pass(gdrop, alice, START - 1, signerKey);
        _fund(alice, 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.PassExpired.selector, uint256(START - 1)));
        minter.mintWithUsdcPass{value: REWARD}(gdrop, 1, alice, _legs(), old);
    }

    /// A pass signed by the right signer for the right (drop, to, deadline) under another
    /// EIP-712 domain: the digest the signer signed for chain/minter/name/version.
    function _passUnder(uint256 chainId, address verifying, string memory name, string memory version)
        internal
        view
        returns (YolkoMinter.MintPass memory)
    {
        bytes32 domain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(name)), keccak256(bytes(version)), chainId, verifying)
        );
        bytes32 d = keccak256(
            abi.encodePacked("\x19\x01", domain, keccak256(abi.encode(PASS_TYPEHASH, gdrop, alice, uint256(START + 60))))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, d);
        return YolkoMinter.MintPass(START + 60, abi.encodePacked(r, s, v));
    }

    // @matrix J-02 E-22
    /// Cross-domain replay: another stack's minter (v2), another chain (Base Sepolia /
    /// Base), another name or version. Same signer, drop, recipient and deadline: BadPass.
    function test_J02_passFromAnotherDomain_rejected() public {
        vm.warp(START);
        address v2 = makeAddr("minter-v2");
        uint256 other = block.chainid == 8453 ? 84532 : 8453;
        _expectPassRevert(alice, alice, _passUnder(block.chainid, v2, "YolkoMinter", "1"), YolkoMinter.BadPass.selector);
        _expectPassRevert(alice, alice, _passUnder(other, address(minter), "YolkoMinter", "1"), YolkoMinter.BadPass.selector);
        _expectPassRevert(alice, alice, _passUnder(block.chainid, address(minter), "YolkoMinter", "2"), YolkoMinter.BadPass.selector);
        _expectPassRevert(alice, alice, _passUnder(block.chainid, address(minter), "Yolko", "1"), YolkoMinter.BadPass.selector);
        // control: the same builder under this domain mints
        _passMintUsdc(gdrop, alice, alice, 1, _passUnder(block.chainid, address(minter), "YolkoMinter", "1"));
        assertEq(I721(gdrop).ownerOf(1), alice);
    }

    // @matrix J-02 E-22
    /// A chain split after signing: the cached domain separator is rebuilt for the new
    /// chain id (OZ EIP712), so a pass signed before the split is rejected after it.
    function test_J02_passAfterChainIdChange_rejected() public {
        vm.warp(START);
        YolkoMinter.MintPass memory ps = _pass(gdrop, alice, START + 60, signerKey);
        vm.chainId(block.chainid + 1);
        _expectPassRevert(alice, alice, ps, YolkoMinter.BadPass.selector);
    }

    // @matrix J-02 E-22
    function testFuzz_J02_passForAnyOtherChainOrMinter_rejected(uint64 chainId, address verifying) public {
        vm.assume(chainId != block.chainid || verifying != address(minter));
        vm.warp(START);
        _expectPassRevert(alice, alice, _passUnder(chainId, verifying, "YolkoMinter", "1"), YolkoMinter.BadPass.selector);
    }

    /// The payer can be anyone (R-5 is about who pays, not who receives); the pass binds `to`.
    function test_pass_boundToRecipient_anyPayer() public {
        vm.warp(START);
        _passMintUsdc(gdrop, bob, alice, 1, _pass(gdrop, alice, START + 60, signerKey));
        assertEq(I721(gdrop).ownerOf(1), alice);
        assertEq(minter.mintedTo(gdrop, alice), 1);
        assertEq(minter.mintedTo(gdrop, bob), 0);
    }

    function test_windowLimit_thenPublicTotal() public {
        vm.warp(START);
        YolkoMinter.MintPass memory ps = _pass(gdrop, alice, UNTIL, signerKey);
        _passMintUsdc(gdrop, alice, alice, 2, ps);
        _fund(alice, 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 3, WINDOW_MAX));
        minter.mintWithUsdcPass{value: REWARD}(gdrop, 1, alice, _legs(), ps);
        // until is exclusive: from UNTIL on, the gate is open to all, no pass needed
        vm.warp(UNTIL);
        _mint(gdrop, bob, 5); // a newcomer takes the full 5
        _mint(gdrop, alice, 3); // 2 in the window + 3 = 5
        _expectPlainRevert(alice, 1, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 6, SALE_MAX));
        _expectPlainRevert(bob, 1, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 6, SALE_MAX));
        // a pass entry after the window behaves as the plain one (the pass is not checked)
        _fund(alice, 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 6, SALE_MAX));
        minter.mintWithUsdcPass{value: REWARD}(gdrop, 1, alice, _legs(), ps);
    }

    function test_passEntry_afterWindow_ignoresPass() public {
        vm.warp(UNTIL);
        _passMintUsdc(gdrop, alice, alice, 1, YolkoMinter.MintPass(0, ""));
        assertEq(I721(gdrop).ownerOf(1), alice);
    }

    function test_beforeStart_saleClosedFirst() public {
        _expectPassRevert(
            alice,
            alice,
            _pass(gdrop, alice, START + 60, signerKey),
            YolkoMinter.SaleClosed.selector,
            abi.encode(START, END)
        );
    }

    /// One pass call must not leave a "passed" flag for a second, plain call in the same tx.
    function test_passFlag_doesNotLeakWithinTx() public {
        vm.warp(START);
        Batcher b = new Batcher();
        usdcT.mint(address(b), 2 * PRICE_USDC);
        vm.deal(address(b), 2 * REWARD);
        YolkoMinter.MintPass memory ps = _pass(gdrop, address(b), START + 60, signerKey);
        vm.expectRevert(YolkoMinter.Gated.selector);
        b.passThenPlain(minter, gdrop, address(ethPool), address(stockPool), ps, address(usdcT));
    }

    // ------------------------------------------------------------ setGate / closeGate

    function test_setGate_rules() public {
        address dr = _dropWith(START, END, SALE_MAX);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotCreator.selector, address(this)));
        minter.setGate(dr, signer, UNTIL, 2);
        vm.startPrank(creator);
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, address(0), UNTIL, 2);
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, START, 2); // until must be after start
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, END + 1, 2); // until within the sale
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, UNTIL, SALE_MAX + 1); // window limit above the sale's
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, UNTIL, 0); // "unlimited" above a limited sale
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NoSale.selector, address(0xdead)));
        minter.setGate(address(0xdead), signer, UNTIL, 2);
        vm.expectEmit(true, false, false, true, address(minter));
        emit YolkoMinter.GateSet(dr, signer, END, SALE_MAX);
        minter.setGate(dr, signer, END, SALE_MAX); // edges: until == end, max == sale max
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.GateAlreadySet.selector, dr));
        minter.setGate(dr, signer, UNTIL, 2);
        vm.stopPrank();
        YolkoMinter.Gate memory g = minter.gateOf(dr);
        assertEq(g.signer, signer);
        assertEq(g.until, END);
        assertEq(g.maxPerAddress, SALE_MAX);
    }

    function test_setGate_afterStart_reverts() public {
        address dr = _dropWith(START, END, SALE_MAX);
        vm.warp(START);
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, UNTIL, 2);
    }

    // @matrix A-14 I-16 I-18 E-21
    /// F1.5 (b), user decision 2026-12-01: the window limit is required even when the sale
    /// is unlimited (a pass has no nonce, so 0 would let one pass take the whole window).
    function test_setGate_unlimitedSale_needsWindowLimit() public {
        address dr = _dropWith(START, END, 0);
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, UNTIL, 0);
        vm.prank(creator);
        minter.setGate(dr, signer, UNTIL, type(uint32).max); // any non-zero limit on an unlimited sale
        assertEq(minter.gateOf(dr).maxPerAddress, type(uint32).max);
        vm.warp(START);
        vm.expectRevert(YolkoMinter.Gated.selector);
        this.plainMintExternal(dr, alice);
        _passMintUsdc(dr, alice, alice, 7, _pass(dr, alice, START + 60, signerKey));
        assertEq(minter.mintedTo(dr, alice), 7, "the gate counts even on an unlimited sale");
    }

    // @matrix A-14 I-18 J-03 E-21
    /// F1.5 (b): a reused pass (no nonce) is bounded by the window limit on the recipient's
    /// counter, whoever pays; after the window the unlimited sale has no cap.
    function test_unlimitedSale_passReuseCappedByWindow() public {
        address dr = _dropWith(START, END, 0);
        vm.prank(creator);
        minter.setGate(dr, signer, UNTIL, 3);
        vm.warp(START);
        YolkoMinter.MintPass memory ps = _pass(dr, alice, UNTIL, signerKey);
        _passMintUsdc(dr, alice, alice, 2, ps);
        _passMintUsdc(dr, bob, alice, 1, ps); // same pass, another payer, same recipient
        _fund(bob, 1);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 4, 3));
        minter.mintWithUsdcPass{value: REWARD}(dr, 1, alice, _legs(), ps);
        assertEq(minter.mintedTo(dr, alice), 3);
        assertEq(minter.mintedTo(dr, bob), 0);
        vm.warp(UNTIL);
        _mint(dr, alice, 10);
        assertEq(minter.mintedTo(dr, alice), 13, "public phase of an unlimited sale: no cap");
    }

    // @matrix A-14 J-03
    /// A nonce-less pass replayed in any split of quantities, by any payers, never takes
    /// the recipient past the window limit; the replay that would is OverLimit.
    function testFuzz_A14_passReplay_neverPastWindowLimit(uint8 limit_, uint8[6] calldata qs, uint8 payerBits) public {
        uint32 limit = uint32(bound(limit_, 1, 6));
        address dr = _dropWith(START, END, 0);
        vm.prank(creator);
        minter.setGate(dr, signer, UNTIL, limit);
        vm.warp(START);
        YolkoMinter.MintPass memory ps = _pass(dr, alice, UNTIL, signerKey);
        uint256 have;
        for (uint256 i; i < qs.length; i++) {
            uint256 q = bound(qs[i], 1, 3);
            address payer = (payerBits >> i) & 1 == 1 ? bob : alice;
            _fund(payer, q);
            vm.prank(payer);
            if (have + q > limit) {
                vm.expectRevert(abi.encodeWithSelector(YolkoMinter.OverLimit.selector, have + q, uint256(limit)));
                minter.mintWithUsdcPass{value: REWARD * q}(dr, q, alice, _legs(), ps);
            } else {
                minter.mintWithUsdcPass{value: REWARD * q}(dr, q, alice, _legs(), ps);
                have += q;
            }
            assertEq(minter.mintedTo(dr, alice), have);
            assertLe(have, limit);
        }
        assertEq(I721(dr).balanceOf(alice), have);
        assertEq(minter.mintedTo(dr, bob), 0, "the payer's counter is untouched");
    }

    function testFuzz_setGate_bounds_unlimitedSale(uint32 maxPer) public {
        address dr = _dropWith(START, END, 0);
        vm.prank(creator);
        if (maxPer == 0) vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, UNTIL, maxPer);
    }

    function test_closeGate_onlyNarrows() public {
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.NotCreator.selector, address(this)));
        minter.closeGate(gdrop);
        vm.warp(START + 10);
        vm.expectEmit(true, false, false, true, address(minter));
        emit YolkoMinter.GateClosed(gdrop, START + 10);
        vm.prank(creator);
        minter.closeGate(gdrop);
        assertEq(minter.gateOf(gdrop).until, START + 10);
        assertEq(minter.gateOf(gdrop).signer, signer, "signer stays");
        _mint(gdrop, alice, 5); // public now, the sale limit holds
        _expectPlainRevert(alice, 1, abi.encodeWithSelector(YolkoMinter.OverLimit.selector, 6, SALE_MAX));
        // a later close never widens it again
        vm.warp(START + 500);
        vm.prank(creator);
        minter.closeGate(gdrop);
        assertEq(minter.gateOf(gdrop).until, START + 10);
        // and setGate cannot re-open it
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.GateAlreadySet.selector, gdrop));
        minter.setGate(gdrop, signer, END, 2);
    }

    function test_closeGate_beforeStart_noWindow() public {
        vm.prank(creator);
        minter.closeGate(gdrop);
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(YolkoMinter.GateAlreadySet.selector, gdrop));
        minter.setGate(gdrop, signer, UNTIL, 2);
        vm.warp(START);
        _mint(gdrop, alice, 1); // no pass needed
    }

    function test_closeGate_noGate_reverts() public {
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.closeGate(drop);
    }

    /// Ungated drops: unchanged (no gate, the plain entries mint).
    function test_ungatedDrop_unchanged() public {
        address dr = _newDrop(creator); // setUp's drop window (D79: 30 days) closed before T0
        _mint(dr, alice, 3);
        assertEq(minter.gateOf(dr).signer, address(0));
    }

    // ------------------------------------------------------------ time fuzz

    function testFuzz_gateWindow(uint64 t, uint64 untilOff) public {
        uint64 until_ = START + 1 + uint64(bound(untilOff, 0, END - START - 1));
        address dr = _dropWith(START, END, SALE_MAX);
        vm.prank(creator);
        minter.setGate(dr, signer, until_, WINDOW_MAX);
        t = uint64(bound(t, T0, END + 100));
        vm.warp(t);
        bool open = t >= START && t < END;
        bool gated = t < until_;
        _fund(alice, 1);
        vm.prank(alice);
        if (!open) vm.expectRevert(abi.encodeWithSelector(YolkoMinter.SaleClosed.selector, START, END));
        else if (gated) vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithUsdc{value: REWARD}(dr, 1, alice, _legs());
        YolkoMinter.MintPass memory ps = _pass(dr, bob, t, signerKey);
        _fund(bob, 1);
        vm.prank(bob);
        if (!open) vm.expectRevert(abi.encodeWithSelector(YolkoMinter.SaleClosed.selector, START, END));
        minter.mintWithUsdcPass{value: REWARD}(dr, 1, bob, _legs(), ps);
    }

    function testFuzz_setGate_bounds(uint64 until_, uint32 maxPer) public {
        address dr = _dropWith(START, END, SALE_MAX);
        bool ok = until_ > START && until_ <= END && maxPer != 0 && maxPer <= SALE_MAX;
        vm.prank(creator);
        if (!ok) vm.expectRevert(YolkoMinter.BadGate.selector);
        minter.setGate(dr, signer, until_, maxPer);
    }

    // ------------------------------------------------------------ helpers

    function plainMintExternal(address dr, address to) external {
        _fund(to, 1);
        vm.prank(to);
        minter.mintWithUsdc{value: REWARD}(dr, 1, to, _legs());
    }

    /// Plan open item: the gate's gas cost. Same stack, same price, a first mint of 1 to a fresh
    /// recipient after one warm-up mint on each drop: plain mintWithUsdc on an ungated drop vs
    /// mintWithUsdcPass on the gated one.
    /// Prints both (forge test -vv); asserts only that the pass path costs more than the plain one.
    function test_gas_gatedPassVsPlain() public {
        address plain = _dropWith(START, END, SALE_MAX);
        vm.warp(START);
        address carol = makeAddr("carol");
        address dave = makeAddr("dave");
        _fund(carol, 1);
        _fund(dave, 1);
        YolkoMinter.MintPass memory ps = _pass(gdrop, dave, START + 600, signerKey);
        // Warm the shared state (pool, tokens, both drops' first-mint slots) with one mint each,
        // so the measured calls differ only by the gate.
        this.plainMintExternal(plain, alice);
        _passMintUsdc(gdrop, bob, bob, 1, _pass(gdrop, bob, START + 600, signerKey));

        vm.prank(carol);
        uint256 g0 = gasleft();
        minter.mintWithUsdc{value: REWARD}(plain, 1, carol, _legs());
        uint256 plainGas = g0 - gasleft();

        vm.prank(dave);
        g0 = gasleft();
        minter.mintWithUsdcPass{value: REWARD}(gdrop, 1, dave, _legs(), ps);
        uint256 passGas = g0 - gasleft();

        emit log_named_uint("gate_gas plain", plainGas);
        emit log_named_uint("gate_gas pass", passGas);
        emit log_named_int("gate_gas delta", int256(passGas) - int256(plainGas));
        assertGt(passGas, plainGas);
    }

    function _pass(address dr, address to, uint256 deadline, uint256 key)
        internal
        view
        returns (YolkoMinter.MintPass memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, minter.mintPassDigest(dr, to, deadline));
        return YolkoMinter.MintPass(deadline, abi.encodePacked(r, s, v));
    }

    // @matrix I-21
    /// The gate's last second: `until − 1` is Gated without a pass, `until` (exclusive, YM:589)
    /// opens the plain entry and the window limit no longer applies.
    function test_I21_gateClosingSecond() public {
        vm.warp(UNTIL - 1);
        _fund(alice, 1);
        vm.prank(alice);
        vm.expectRevert(YolkoMinter.Gated.selector);
        minter.mintWithUsdc{value: REWARD}(gdrop, 1, alice, _legs());
        vm.warp(UNTIL);
        _fund(alice, WINDOW_MAX + 1);
        vm.prank(alice);
        minter.mintWithUsdc{value: REWARD * (WINDOW_MAX + 1)}(gdrop, WINDOW_MAX + 1, alice, _legs());
        assertEq(minter.mintedTo(gdrop, alice), WINDOW_MAX + 1, "past the window limit, under the sale limit");
    }

    function _fund(address who, uint256 q) internal {
        usdcT.mint(who, PRICE_USDC * q);
        vm.deal(who, who.balance + REWARD * q);
        vm.prank(who);
        usdcT.approve(address(minter), type(uint256).max);
    }

    function _passMintUsdc(address dr, address payer, address to, uint256 q, YolkoMinter.MintPass memory ps) internal {
        _fund(payer, q);
        vm.prank(payer);
        minter.mintWithUsdcPass{value: REWARD * q}(dr, q, to, _legs(), ps);
    }

    function _expectPassRevert(address payer, address to, YolkoMinter.MintPass memory ps, bytes4 sel) internal {
        _fund(payer, 1);
        vm.prank(payer);
        vm.expectRevert(sel);
        minter.mintWithUsdcPass{value: REWARD}(gdrop, 1, to, _legs(), ps);
    }

    function _expectPassRevert(address payer, address to, YolkoMinter.MintPass memory ps, bytes4 sel, bytes memory args)
        internal
    {
        _fund(payer, 1);
        vm.prank(payer);
        vm.expectRevert(abi.encodePacked(sel, args));
        minter.mintWithUsdcPass{value: REWARD}(gdrop, 1, to, _legs(), ps);
    }

    function _expectPlainRevert(address to, uint256 q, bytes memory err) internal {
        _fund(to, q);
        vm.prank(to);
        vm.expectRevert(err);
        minter.mintWithUsdc{value: REWARD * q}(gdrop, q, to, _legs());
    }

    function _dropWith(uint64 start, uint64 end, uint32 maxPer) internal returns (address dr) {
        DropController.DropParams memory p = _params();
        p.saleStart = start;
        p.duration = uint32(end - (start > block.timestamp ? start : uint64(block.timestamp)));
        p.maxPerAddress = maxPer;
        vm.prank(creator);
        dr = controller.createDrop(p);
        deployer.verifyDrop(stack, dr);
    }
}

interface IERC20Min {
    function approve(address, uint256) external returns (bool);
}

/// Two mints in one transaction: a pass mint, then a plain one.
contract Batcher {
    function passThenPlain(YolkoMinter m, address dr, address ethPool, address pool, YolkoMinter.MintPass calldata ps, address usdc)
        external
    {
        IERC20Min(usdc).approve(address(m), type(uint256).max);
        YolkoMinter.Legs memory l; // D99 P8: the single-stock drop's one leg
        l.pools = new address[](1);
        l.pools[0] = pool;
        l.minStockOutPerToken = new uint256[](1);
        m.mintWithUsdcPass{value: m.MINT_FEE()}(dr, 1, address(this), l, ps);
        m.mintWithUsdc{value: m.MINT_FEE()}(dr, 1, address(this), l);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
}
