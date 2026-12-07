// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseFork} from "../utils/BaseFork.sol";
import {Test, console2} from "forge-std/Test.sol";
import {DeployL0_1155} from "../../script/DeployL0_1155.s.sol";

/// S16 (b) + (d): our L0 1155 deploy on a Base mainnet fork.
///
/// Measures, does not assume: every reward recipient's ProtocolRewards balance
/// is read before and after the mint, and the test asserts on those deltas.
/// The design notes split is derived from constants; these numbers are the first
/// measurement of it on OUR deployment.
///
/// Run: BASE_FORK=true BASE_RPC_URL=<archive RPC> forge test --match-path 'test/fork/*' -vv
contract L0_1155ForkTest is Test {
    uint256 constant MINT_FEE = 0.000111 ether;
    uint256 constant PRICE = 0.001 ether;

    DeployL0_1155 deployer;
    DeployL0_1155.L0 d;

    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury-safe");
    address creator = makeAddr("creator");
    address receiver = makeAddr("royalty-receiver"); // stands in for RoyaltyReceiver until L1 exists
    address collector = makeAddr("collector");
    address referrer = makeAddr("referrer");

    bool forked;

    function setUp() public {
        if (!vm.envOr("BASE_FORK", false)) return;
        BaseFork.select();
        forked = true;
        deployer = new DeployL0_1155();
        d = deployer.deploy(owner, treasury);
        vm.deal(collector, 1 ether);
    }

    modifier onlyFork() {
        if (!forked) return;
        _;
    }

    // ------------------------------------------------------------- wiring

    function test_wiringMatchesParameters() public onlyFork {
        // UpgradeGate.initialize was called by the deployer contract with `owner`.
        deployer.verify(d, owner, treasury);
        assertEq(IImpl(d.impl).mintFee(), MINT_FEE, "mintFee is a code constant and must not change");
    }

    function test_upgradeGateInitializeIsOneShot() public onlyFork {
        // The unguarded initializer must already be consumed after deploy.
        vm.expectRevert();
        IUpgradeGate(d.upgradeGate).initialize(address(0xBAD));
    }

    // ------------------------------------------------------------- R5 + fallbacks

    function test_freeMint_unassignedReferrals_fallToTreasury() public onlyFork {
        (address c, uint256 id) = _create(address(0), 0);
        Deltas memory x = _mint(c, id, 1, new address[](0), MINT_FEE);
        _log("free mint, no createReferral, no mintReferral", x);
        assertEq(x.total, MINT_FEE, "ProtocolRewards deposits must equal the fee");
        assertGt(x.treasury, 0, "R5: Zora share must reach the treasury");
        assertEq(x.referrer, 0);
        assertEq(x.treasury + x.receiver + x.collector + x.creator, x.total, "nothing may go elsewhere");
    }

    function test_paidMint_unassignedReferrals_fallToTreasury() public onlyFork {
        (address c, uint256 id) = _create(address(0), PRICE);
        uint256 receiverEthBefore = receiver.balance;
        Deltas memory x = _mint(c, id, 1, new address[](0), MINT_FEE + PRICE);
        _log("paid mint, no createReferral, no mintReferral", x);
        assertEq(x.total, MINT_FEE);
        assertGt(x.treasury, 0);
        assertEq(x.treasury + x.receiver + x.collector + x.creator, x.total);
        // Sale proceeds go to fundsRecipient (= receiver) as plain ETH, not via ProtocolRewards.
        assertEq(receiver.balance - receiverEthBefore, PRICE, "sale price must reach fundsRecipient");
    }

    function test_paidMint_withCreateReferralAndMintReferral() public onlyFork {
        (address c, uint256 id) = _create(treasury, PRICE);
        address[] memory rr = new address[](1);
        rr[0] = referrer;
        Deltas memory x = _mint(c, id, 1, rr, MINT_FEE + PRICE);
        _log("paid mint, createReferral = treasury, mintReferral = referrer", x);
        assertEq(x.total, MINT_FEE);
        assertGt(x.referrer, 0, "mint referral must be paid to rewardsRecipients[0]");
        assertEq(x.treasury + x.receiver + x.collector + x.creator + x.referrer, x.total);
    }

    function test_freeMint_withCreateReferralAndMintReferral() public onlyFork {
        (address c, uint256 id) = _create(treasury, 0);
        address[] memory rr = new address[](1);
        rr[0] = referrer;
        Deltas memory x = _mint(c, id, 1, rr, MINT_FEE);
        _log("free mint, createReferral = treasury, mintReferral = referrer", x);
        assertEq(x.total, MINT_FEE);
        assertGt(x.referrer, 0);
        assertGt(x.receiver, 0, "free mint: creator reward goes to the royalty recipient");
        assertEq(x.treasury + x.receiver + x.collector + x.creator + x.referrer, x.total);
    }

    /// S2 semantics (partial), measured: `firstMinters[tokenId]` is written
    /// ONLY on the premint/delegated path (ZoraCreator1155Impl.sol:880). On a
    /// normal FixedPrice mint it stays zero, so the first-minter slot falls
    /// back to the creator reward recipient (:486-488) on EVERY mint. Collectors
    /// never receive it. design notes assumed otherwise.
    function test_firstMinterSlot_alwaysGoesToCreatorRecipient() public onlyFork {
        (address c, uint256 id) = _create(address(0), PRICE);
        Deltas memory first = _mint(c, id, 1, new address[](0), MINT_FEE + PRICE);
        assertEq(IImpl(c).firstMinters(id), address(0), "not recorded on the FixedPrice path");

        address second = makeAddr("second-collector");
        vm.deal(second, 1 ether);
        IPR pr = IPR(d.protocolRewards);
        uint256 c0 = pr.balanceOf(collector);
        uint256 r0 = pr.balanceOf(receiver);
        vm.prank(second);
        IImpl(c).mint{value: MINT_FEE + PRICE}(d.fixedPrice, id, 1, new address[](0), abi.encode(second));
        assertEq(first.collector, 0, "first mint: the minter gets nothing");
        assertEq(pr.balanceOf(collector) - c0, 0, "second mint: the first collector gets nothing");
        assertEq(pr.balanceOf(receiver) - r0, first.receiver, "slot goes to the creator recipient every time");
    }

    function test_royaltyInfoPointsAtReceiver() public onlyFork {
        (address c, uint256 id) = _create(address(0), 0);
        (address to, uint256 amount) = IImpl(c).royaltyInfo(id, 1 ether);
        assertEq(to, receiver);
        assertEq(amount, 0.05 ether, "500 bps default royalty");
        assertEq(IImpl(c).getCreatorRewardRecipient(id), receiver, "one address, three flows (design notes)");
    }

    // ------------------------------------------------------------- helpers

    struct Deltas {
        uint256 total;
        uint256 treasury;
        uint256 receiver;
        uint256 collector;
        uint256 creator;
        uint256 referrer;
    }

    function _create(address createReferral, uint256 price) internal returns (address c, uint256 id) {
        id = 1;
        bytes[] memory actions = new bytes[](3);
        actions[0] = createReferral == address(0)
            // maxSupply 0 is NOT an open edition in this impl (it reverts
            // CannotMintMoreTokens despite the interface comment); open = max.
            ? abi.encodeCall(IImpl.setupNewToken, ("ipfs://token", type(uint256).max))
            : abi.encodeCall(IImpl.setupNewTokenWithCreateReferral, ("ipfs://token", type(uint256).max, createReferral));
        actions[1] = abi.encodeCall(IImpl.addPermission, (id, d.fixedPrice, 4 /* PERMISSION_BIT_MINTER */ ));
        actions[2] = abi.encodeCall(
            IImpl.callSale,
            (
                id,
                d.fixedPrice,
                abi.encodeCall(
                    IFixedPrice.setSale,
                    (id, IFixedPrice.SalesConfig(0, type(uint64).max, 0, uint96(price), receiver))
                )
            )
        );
        vm.prank(creator);
        c = IFactory(d.factory).createContract(
            "ipfs://contract", "fork-test", IImpl.RoyaltyConfiguration(0, 500, receiver), payable(creator), actions
        );
    }

    function _mint(address c, uint256 id, uint256 qty, address[] memory rr, uint256 value)
        internal
        returns (Deltas memory x)
    {
        IPR pr = IPR(d.protocolRewards);
        uint256 supplyBefore = address(pr).balance;
        uint256[5] memory b = [
            pr.balanceOf(treasury),
            pr.balanceOf(receiver),
            pr.balanceOf(collector),
            pr.balanceOf(creator),
            pr.balanceOf(referrer)
        ];
        vm.prank(collector);
        IImpl(c).mint{value: value}(d.fixedPrice, id, qty, rr, abi.encode(collector));
        assertEq(IImpl(c).balanceOf(collector, id), qty);
        x.total = address(pr).balance - supplyBefore;
        x.treasury = pr.balanceOf(treasury) - b[0];
        x.receiver = pr.balanceOf(receiver) - b[1];
        x.collector = pr.balanceOf(collector) - b[2];
        x.creator = pr.balanceOf(creator) - b[3];
        x.referrer = pr.balanceOf(referrer) - b[4];
    }

    function _log(string memory label, Deltas memory x) internal pure {
        console2.log(label);
        console2.log("  total     wei", x.total);
        console2.log("  treasury  wei", x.treasury);
        console2.log("  receiver  wei", x.receiver);
        console2.log("  collector wei", x.collector);
        console2.log("  creator   wei", x.creator);
        console2.log("  referrer  wei", x.referrer);
    }
}

interface IImpl {
    struct RoyaltyConfiguration {
        uint32 royaltyMintSchedule;
        uint32 royaltyBPS;
        address royaltyRecipient;
    }

    function mintFee() external view returns (uint256);
    function setupNewToken(string calldata uri, uint256 maxSupply) external returns (uint256);
    function setupNewTokenWithCreateReferral(string calldata uri, uint256 maxSupply, address createReferral)
        external
        returns (uint256);
    function addPermission(uint256 tokenId, address user, uint256 bits) external;
    function callSale(uint256 tokenId, address salesConfig, bytes calldata data) external;
    function mint(address minter, uint256 tokenId, uint256 qty, address[] calldata rr, bytes calldata args)
        external
        payable;
    function balanceOf(address account, uint256 id) external view returns (uint256);
    function royaltyInfo(uint256 tokenId, uint256 salePrice) external view returns (address, uint256);
    function getCreatorRewardRecipient(uint256 tokenId) external view returns (address);
    function firstMinters(uint256 tokenId) external view returns (address);
}

interface IFixedPrice {
    struct SalesConfig {
        uint64 saleStart;
        uint64 saleEnd;
        uint64 maxTokensPerAddress;
        uint96 pricePerToken;
        address fundsRecipient;
    }

    function setSale(uint256 tokenId, SalesConfig calldata config) external;
}

interface IFactory {
    function createContract(
        string calldata uri,
        string calldata name,
        IImpl.RoyaltyConfiguration calldata royalty,
        address payable defaultAdmin,
        bytes[] calldata setupActions
    ) external returns (address);
}

interface IPR {
    function balanceOf(address) external view returns (uint256);
}

interface IUpgradeGate {
    function initialize(address owner) external;
}
