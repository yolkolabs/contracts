// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BaseFork} from "../utils/BaseFork.sol";
import {Test, console2} from "forge-std/Test.sol";
import {DeployL0_1155} from "../../script/DeployL0_1155.s.sol";

/// D10: premint is the only 1155 create path, so the collector who brings a
/// token on-chain is recorded as its first minter and receives the
/// first-minter slot of EVERY later mint of that token. Measured on our L0
/// deploy on a Base fork; balances are read before/after, nothing assumed.
///
/// Run: BASE_FORK=true BASE_RPC_URL=<archive RPC> forge test --match-path 'test/fork/*' -vv
contract PremintForkTest is Test {
    uint256 constant MINT_FEE = 0.000111 ether;
    uint256 constant PRICE = 0.001 ether;

    // Copied from ZoraCreator1155Attribution.sol (Sourcify input of the pinned
    // impl). If these drift the signature check fails and every test here does.
    bytes32 constant TYPE_HASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 constant TOKEN_DOMAIN_V2 = keccak256(
        "TokenCreationConfig(string tokenURI,uint256 maxSupply,uint64 maxTokensPerAddress,uint96 pricePerToken,uint64 mintStart,uint64 mintDuration,uint32 royaltyBPS,address payoutRecipient,address fixedPriceMinter,address createReferral)"
    );
    bytes32 constant ATTRIBUTION_DOMAIN_V2 = keccak256(
        "CreatorAttribution(TokenCreationConfig tokenConfig,uint32 uid,uint32 version,bool deleted)TokenCreationConfig(string tokenURI,uint256 maxSupply,uint64 maxTokensPerAddress,uint96 pricePerToken,uint64 mintStart,uint64 mintDuration,uint32 royaltyBPS,address payoutRecipient,address fixedPriceMinter,address createReferral)"
    );
    bytes32 constant HASHED_VERSION_2 = keccak256("2");

    DeployL0_1155.L0 d;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury-safe");
    address receiver = makeAddr("royalty-receiver");
    address collector = makeAddr("collector");
    address second = makeAddr("second-collector");
    address referrer = makeAddr("referrer");
    address creator;
    uint256 creatorPk;
    bool forked;

    function setUp() public {
        if (!vm.envOr("BASE_FORK", false)) return;
        BaseFork.select();
        forked = true;
        (creator, creatorPk) = makeAddrAndKey("creator");
        d = new DeployL0_1155().deploy(owner, treasury);
        vm.deal(collector, 1 ether);
        vm.deal(second, 1 ether);
    }

    modifier onlyFork() {
        if (!forked) return;
        _;
    }

    // ------------------------------------------------------------- tests

    function test_collectorWhoPremintsIsFirstMinter_andEarnsOnEveryLaterMint() public onlyFork {
        IPR pr = IPR(d.protocolRewards);
        (P.ContractConfig memory cc, P.Encoded memory enc, bytes memory sig, address collection) = _signed(PRICE, 1);
        assertEq(collection.code.length, 0, "collection does not exist before the first mint (gasless create)");

        uint256 c0 = pr.balanceOf(collector);
        vm.prank(collector);
        P.Result memory res = IPreminter(d.preminter).premint{value: MINT_FEE + PRICE}(
            cc, address(0), enc, sig, 1, _args(collector, referrer), collector, address(0)
        );
        assertEq(res.contractAddress, collection, "deterministic collection address");
        assertTrue(res.createdNewContract);
        uint256 id = res.tokenId;
        assertEq(IImpl(collection).firstMinters(id), collector, "first minter recorded");
        uint256 firstMintSlot = pr.balanceOf(collector) - c0;
        console2.log("first mint : first-minter slot to collector wei", firstMintSlot);
        assertGt(firstMintSlot, 0, "collector earns on its own first mint");

        // A later mint by someone else, through the normal mint path.
        uint256 c1 = pr.balanceOf(collector);
        uint256 r1 = pr.balanceOf(receiver);
        vm.prank(second);
        IImpl(collection).mint{value: MINT_FEE + PRICE}(d.fixedPrice, id, 1, new address[](0), abi.encode(second));
        uint256 laterSlot = pr.balanceOf(collector) - c1;
        console2.log("later mint : first-minter slot to collector wei", laterSlot);
        assertEq(laterSlot, firstMintSlot, "same slot on every later mint");
        assertEq(pr.balanceOf(receiver) - r1, 0, "paid mint: creator recipient gets the sale price, not the slot");

        assertEq(IImpl(collection).balanceOf(collector, id), 1);
        assertEq(IImpl(collection).balanceOf(second, id), 1);
    }

    function test_premintWiresReceiverTreasuryAndReferrer() public onlyFork {
        IPR pr = IPR(d.protocolRewards);
        (P.ContractConfig memory cc, P.Encoded memory enc, bytes memory sig, address collection) = _signed(PRICE, 1);
        uint256 t0 = pr.balanceOf(treasury);
        uint256 f0 = pr.balanceOf(referrer);
        uint256 e0 = receiver.balance;
        vm.prank(collector);
        P.Result memory res = IPreminter(d.preminter).premint{value: MINT_FEE + PRICE}(
            cc, address(0), enc, sig, 1, _args(collector, referrer), collector, address(0)
        );
        uint256 id = res.tokenId;
        assertEq(IImpl(collection).createReferrals(id), treasury, "createReferral from the signed config");
        assertGt(pr.balanceOf(treasury) - t0, 0, "R1 + R5");
        assertGt(pr.balanceOf(referrer) - f0, 0, "mint referral paid to mintRewardsRecipients[0]");
        assertEq(receiver.balance - e0, PRICE, "sale price to payoutRecipient");
        (address to,) = IImpl(collection).royaltyInfo(id, 1 ether);
        assertEq(to, receiver, "royalty to payoutRecipient");
        assertEq(IImpl(collection).getCreatorRewardRecipient(id), receiver);
    }

    function test_freePremint_collectorEarnsSlot() public onlyFork {
        IPR pr = IPR(d.protocolRewards);
        (P.ContractConfig memory cc, P.Encoded memory enc, bytes memory sig,) = _signed(0, 1);
        uint256 c0 = pr.balanceOf(collector);
        vm.prank(collector);
        IPreminter(d.preminter).premint{value: MINT_FEE}(
            cc, address(0), enc, sig, 1, _args(collector, referrer), collector, address(0)
        );
        uint256 slot = pr.balanceOf(collector) - c0;
        console2.log("free premint: first-minter slot to collector wei", slot);
        assertGt(slot, 0);
    }

    /// Property our wrapper must neutralise: `firstMinter` is a free argument.
    function test_firstMinterIsCallerChosen_wrapperMustPinIt() public onlyFork {
        (P.ContractConfig memory cc, P.Encoded memory enc, bytes memory sig, address collection) = _signed(PRICE, 1);
        address stranger = makeAddr("stranger");
        vm.prank(collector);
        P.Result memory res = IPreminter(d.preminter).premint{value: MINT_FEE + PRICE}(
            cc, address(0), enc, sig, 1, _args(collector, address(0)), stranger, address(0)
        );
        assertEq(IImpl(collection).firstMinters(res.tokenId), stranger, "any address can be named first minter");
    }

    function test_signatureFromNonAdminIsRejected() public onlyFork {
        (P.ContractConfig memory cc, P.Encoded memory enc,, address collection) = _signed(PRICE, 1);
        (, uint256 otherPk) = makeAddrAndKey("not-the-creator");
        bytes memory bad = _sign(otherPk, collection, enc, 1);
        vm.prank(collector);
        vm.expectRevert();
        IPreminter(d.preminter).premint{value: MINT_FEE + PRICE}(
            cc, address(0), enc, bad, 1, _args(collector, address(0)), collector, address(0)
        );
    }

    // ------------------------------------------------------------- helpers

    function _token(uint256 price) internal view returns (P.TokenV2 memory) {
        return P.TokenV2({
            tokenURI: "ipfs://token",
            maxSupply: type(uint256).max, // 0 is NOT open edition (S16 F17)
            maxTokensPerAddress: 0,
            pricePerToken: uint96(price),
            mintStart: 0,
            mintDuration: 0,
            royaltyBPS: 500,
            payoutRecipient: receiver,
            fixedPriceMinter: d.fixedPrice,
            createReferral: treasury
        });
    }

    function _signed(uint256 price, uint32 uid)
        internal
        view
        returns (P.ContractConfig memory cc, P.Encoded memory enc, bytes memory sig, address collection)
    {
        cc = P.ContractConfig({
            contractAdmin: creator,
            contractURI: "ipfs://contract",
            contractName: "premint-fork-test",
            additionalAdmins: new address[](0)
        });
        collection = IPreminter(d.preminter).getContractWithAdditionalAdminsAddress(cc);
        enc = P.Encoded({
            uid: uid,
            version: 0,
            deleted: false,
            tokenConfig: abi.encode(_token(price)),
            premintConfigVersion: HASHED_VERSION_2
        });
        sig = _sign(creatorPk, collection, enc, price);
    }

    function _sign(uint256 pk, address collection, P.Encoded memory enc, uint256) internal view returns (bytes memory) {
        P.TokenV2 memory t = abi.decode(enc.tokenConfig, (P.TokenV2));
        bytes32 tokenHash = keccak256(
            abi.encode(
                TOKEN_DOMAIN_V2,
                keccak256(bytes(t.tokenURI)),
                t.maxSupply,
                t.maxTokensPerAddress,
                t.pricePerToken,
                t.mintStart,
                t.mintDuration,
                t.royaltyBPS,
                t.payoutRecipient,
                t.fixedPriceMinter,
                t.createReferral
            )
        );
        bytes32 structHash = keccak256(abi.encode(ATTRIBUTION_DOMAIN_V2, tokenHash, enc.uid, enc.version, enc.deleted));
        bytes32 domain =
            keccak256(abi.encode(TYPE_HASH, keccak256("Preminter"), HASHED_VERSION_2, block.chainid, collection));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _args(address to, address mintReferral) internal pure returns (P.MintArguments memory a) {
        a.mintRecipient = to;
        a.mintComment = "";
        a.mintRewardsRecipients = new address[](mintReferral == address(0) ? 0 : 1);
        if (mintReferral != address(0)) a.mintRewardsRecipients[0] = mintReferral;
    }
}

library P {
    struct ContractConfig {
        address contractAdmin;
        string contractURI;
        string contractName;
        address[] additionalAdmins;
    }

    struct TokenV2 {
        string tokenURI;
        uint256 maxSupply;
        uint64 maxTokensPerAddress;
        uint96 pricePerToken;
        uint64 mintStart;
        uint64 mintDuration;
        uint32 royaltyBPS;
        address payoutRecipient;
        address fixedPriceMinter;
        address createReferral;
    }

    struct Encoded {
        uint32 uid;
        uint32 version;
        bool deleted;
        bytes tokenConfig;
        bytes32 premintConfigVersion;
    }

    struct MintArguments {
        address mintRecipient;
        string mintComment;
        address[] mintRewardsRecipients;
    }

    struct Result {
        address contractAddress;
        uint256 tokenId;
        bool createdNewContract;
    }
}

interface IPreminter {
    function premint(
        P.ContractConfig calldata contractConfig,
        address premintCollection,
        P.Encoded calldata encodedPremintConfig,
        bytes calldata signature,
        uint256 quantityToMint,
        P.MintArguments calldata mintArguments,
        address firstMinter,
        address signerContract
    ) external payable returns (P.Result memory);

    function getContractWithAdditionalAdminsAddress(P.ContractConfig calldata contractConfig)
        external
        view
        returns (address);
}

interface IImpl {
    function firstMinters(uint256 tokenId) external view returns (address);
    function createReferrals(uint256 tokenId) external view returns (address);
    function mint(address minter, uint256 tokenId, uint256 qty, address[] calldata rr, bytes calldata args)
        external
        payable;
    function balanceOf(address account, uint256 id) external view returns (uint256);
    function royaltyInfo(uint256 tokenId, uint256 salePrice) external view returns (address, uint256);
    function getCreatorRewardRecipient(uint256 tokenId) external view returns (address);
}

interface IPR {
    function balanceOf(address) external view returns (uint256);
}
