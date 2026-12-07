// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Backed721Setup} from "../utils/Backed721Setup.sol";
import {RevealHelpers} from "../utils/RevealHelpers.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {YolkoMinter} from "../../src/YolkoMinter.sol";
import {YolkoDrop} from "../../src/YolkoDrop.sol";
import {DropController, IYolkoMinterConfig} from "../../src/DropController.sol";
import {MockB20} from "../utils/MockB20.sol";
import {MockCLPool} from "../utils/MockCL.sol";

contract Gate721 is ERC721 {
    constructor() ERC721("Gate", "GATE") {}

    function mint(address to, uint256 id) external {
        _mint(to, id);
    }
}

/// Per-mint delayed reveal, stack layer (plan 2026-12-06 reveal-offset-contract-plan, R-T1 n/o/p,
/// R-T4 gas, R-T9 plain-drop regression): the real DropController, Redeemer and YolkoMinter.
contract MintRevealStackTest is Backed721Setup {
    uint256 constant K = 4;
    address alice = makeAddr("alice");
    address[] stocks;
    mapping(address => address) poolOf;
    Gate721 gate;

    function setUp() public {
        _setUpStack();
        RevealHelpers.installHistory();
        stocks.push(address(stock));
        poolOf[address(stock)] = address(stockPool);
        for (uint256 i = 1; i < K; i++) {
            MockB20 s = new MockB20();
            registry.setStock(address(s), _stockConfig());
            MockCLPool p = new MockCLPool(address(usdcT), address(s), 10, 1e8, uint256(STOCK_PRICE) / 100);
            cl1.register(p);
            s.mint(address(p), 1e14);
            stocks.push(address(s));
            poolOf[address(s)] = address(p);
        }
        gate = new Gate721();
        vm.roll(5_000_000);
    }

    // ------------------------------------------------------------------ helpers

    function _p() internal view returns (DropController.DropParams memory p) {
        p = _params();
        p.stocks = stocks;
        p.editionSize = 400;
    }

    function _none() internal pure returns (IYolkoMinterConfig.Rules memory r) {}

    function _revealed(IYolkoMinterConfig.Rules memory r) internal returns (address dr) {
        vm.prank(creator);
        dr = controller.createDropRevealed(_p(), r);
        deployer.verifyDrop(stack, dr);
    }

    function _legs4() internal view returns (YolkoMinter.Legs memory l) {
        l.pools = new address[](K);
        l.minStockOutPerToken = new uint256[](K);
        for (uint256 j; j < K; j++) {
            l.pools[j] = poolOf[stocks[j]];
        }
    }

    /// Gas of one mintWithUsdc call (qty), measured around the call only.
    function _mintGas(address dr, uint256 q) internal returns (uint256 used) {
        uint256 pay = uint256(minter.saleOf(dr).priceUsdc) * q;
        usdcT.mint(alice, pay);
        vm.deal(alice, alice.balance + REWARD * q);
        YolkoMinter.Legs memory l = _legs4();
        vm.startPrank(alice);
        usdcT.approve(address(minter), pay);
        uint256 g = gasleft();
        minter.mintWithUsdc{value: REWARD * q}(dr, q, alice, l);
        used = g - gasleft();
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ n, p

    function test_n_p_createDropRevealed_noRules_noSetRules_strideIsK() public {
        vm.recordLogs();
        address dr = _revealed(_none());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool enabled;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == dr && logs[i].topics[0] == YolkoDrop.RevealEnabled.selector) {
                assertEq(abi.decode(logs[i].data, (uint8)), K);
                enabled = true;
            }
        }
        assertTrue(enabled, "RevealEnabled(k)");
        assertEq(YolkoDrop(dr).revealStride(), K);
        YolkoMinter.Rules memory r = minter.rulesOf(dr);
        assertEq(r.accessToken, address(0));
        assertEq(r.bonusToken, address(0));
        // mints like any drop; the token keeps stocks[(id-1) % k] whatever its image
        _mintGas(dr, 3);
        for (uint256 id = 1; id <= 3; id++) {
            (address s,) = redeemer.backingOf(dr, id);
            assertEq(s, stocks[(id - 1) % K]);
        }
    }

    function test_n_createDropRevealed_withGate() public {
        IYolkoMinterConfig.Rules memory r;
        r.accessToken = address(gate);
        r.accessKind = 2;
        r.accessThreshold = 1;
        address dr = _revealed(r);
        assertEq(minter.rulesOf(dr).accessToken, address(gate));
        uint256 pay = uint256(minter.saleOf(dr).priceUsdc);
        usdcT.mint(alice, pay);
        vm.deal(alice, REWARD);
        YolkoMinter.Legs memory l = _legs4();
        vm.startPrank(alice);
        usdcT.approve(address(minter), pay);
        vm.expectRevert();
        minter.mintWithUsdc{value: REWARD}(dr, 1, alice, l);
        vm.stopPrank();
        gate.mint(alice, 1);
        _mintGas(dr, 1);
        assertEq(YolkoDrop(dr).totalMinted(), 1);
    }

    /// A partly filled rule set is not dropped silently: setRules validates it (BadRules).
    function test_n_partialRules_reachSetRules() public {
        IYolkoMinterConfig.Rules memory r;
        r.accessThreshold = 1; // no token
        vm.prank(creator);
        vm.expectRevert(YolkoMinter.BadRules.selector);
        controller.createDropRevealed(_p(), r);
    }

    // ------------------------------------------------------------------ o

    function test_o_existingSelectorsAndEventUnchanged() public {
        string memory tup = "(string,string,uint64,uint16,uint128,uint32,uint64,uint32,string,string,uint16,uint16,address[],bool)";
        assertEq(DropController.createDrop.selector, bytes4(keccak256(bytes(string.concat("createDrop(", tup, ")")))));
        assertEq(
            DropController.createDropWithGate.selector,
            bytes4(keccak256(bytes(string.concat("createDropWithGate(", tup, ",(address,uint8,uint32,address,uint256))"))))
        );
        assertEq(
            DropController.DropCreated.selector,
            keccak256("DropCreated(address,address,address[],uint256,uint16,uint16,uint16,bool)")
        );
        vm.prank(creator);
        address plain = controller.createDrop(_p());
        assertEq(YolkoDrop(plain).revealStride(), 0);
        IYolkoMinterConfig.Rules memory r;
        r.accessToken = address(gate);
        r.accessKind = 2;
        r.accessThreshold = 1;
        vm.prank(creator);
        address gated = controller.createDropWithGate(_p(), r);
        assertEq(YolkoDrop(gated).revealStride(), 0);
        _mintGas(plain, 2);
        assertEq(YolkoDrop(plain).tokenURI(2), "ipfs://base/2");
    }

    // ------------------------------------------------------------------ R-T4 gas, R-T1-l through YolkoMinter

    /// Gas of a mint through YolkoMinter: plain drop, revealed drop with nothing ready, and the
    /// worst case (10 ready tokens opened on the way). Logged for S79.
    function test_gas_mintThroughMinter() public {
        vm.prank(creator);
        address plain = controller.createDrop(_p());
        address rev = _revealed(_none());
        _mintGas(plain, 1); // warm the pools and the minter like the second mint of a sale
        _mintGas(rev, 1);
        vm.roll(vm.getBlockNumber() + 2);
        uint256 gPlain = _mintGas(plain, 1);
        uint256 gRevEmpty = _mintGas(rev, 1); // opens id 1 (ready) ...
        vm.roll(vm.getBlockNumber() + 2);
        // ... so build a queue of 12 ready tokens on fresh blocks
        _mintGas(rev, 3);
        _mintGas(rev, 3);
        _mintGas(rev, 3);
        _mintGas(rev, 3);
        vm.roll(vm.getBlockNumber() + 2);
        uint256 up0 = YolkoDrop(rev).revealedUpTo();
        uint256 gRev10 = _mintGas(rev, 1);
        assertEq(YolkoDrop(rev).revealedUpTo() - up0, 10, "opened MINT_REVEAL_MAX");
        emit log_named_uint("gas mint plain drop", gPlain);
        emit log_named_uint("gas mint revealed, opens 1", gRevEmpty);
        emit log_named_uint("gas mint revealed, opens 10", gRev10);
        uint256 g = gasleft();
        YolkoDrop(rev).reveal(50);
        emit log_named_uint("gas reveal(50) opening 3", g - gasleft());
    }

    /// R-T1-l with the real minter: from below YolkoMinter's own per-leg gas guard
    /// (InsufficientGasForLeg, ~2.24M for 4 legs) up to ample, a mint
    /// with 10 ready tokens never reverts, and more gas never opens fewer.
    function test_l_minterMint_neverRevertsForReveal() public {
        address rev = _revealed(_none());
        for (uint256 i; i < 4; i++) {
            _mintGas(rev, 3);
        }
        vm.roll(vm.getBlockNumber() + 2);
        uint256 pay = uint256(minter.saleOf(rev).priceUsdc);
        YolkoMinter.Legs memory l = _legs4();
        uint256 lastOpened;
        bool anySuccess;
        for (uint256 gas = 2_000_000; gas <= 4_000_000; gas += 20_000) {
            uint256 snap = vm.snapshotState();
            usdcT.mint(alice, pay);
            vm.deal(alice, REWARD);
            vm.startPrank(alice);
            usdcT.approve(address(minter), pay);
            (bool ok,) = address(minter).call{gas: gas, value: REWARD}(
                abi.encodeCall(minter.mintWithUsdc, (rev, 1, alice, l))
            );
            vm.stopPrank();
            if (ok) {
                uint256 opened = YolkoDrop(rev).revealedUpTo();
                assertGe(opened, lastOpened, "monotonic in gas");
                lastOpened = opened;
                anySuccess = true;
            } else {
                assertFalse(anySuccess, "once a gas level succeeds, every higher level succeeds");
            }
            vm.revertToState(snap);
        }
        assertEq(lastOpened, 10);
    }
}
