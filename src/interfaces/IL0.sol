// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Minimal views of the pinned L0 (1155 v2.13.2, contracts/lib submodule at commit a6ad2440).
/// Struct layouts are copied from the L0 premint executor and attribution
/// interfaces; an ABI drift fails the premint fork tests.
library PremintTypes {
    struct ContractCreationConfig {
        address contractAdmin;
        string contractURI;
        string contractName;
        address[] additionalAdmins;
    }

    /// Premint config V2: the only version our wrapper accepts (has createReferral).
    struct TokenCreationConfigV2 {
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

    struct PremintConfigEncoded {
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

    struct PremintResult {
        address contractAddress;
        uint256 tokenId;
        bool createdNewContract;
    }

    bytes32 internal constant HASHED_VERSION_2 = keccak256("2");
}

interface IPremintExecutor {
    function premint(
        PremintTypes.ContractCreationConfig calldata contractConfig,
        address premintCollection,
        PremintTypes.PremintConfigEncoded calldata encodedPremintConfig,
        bytes calldata signature,
        uint256 quantityToMint,
        PremintTypes.MintArguments calldata mintArguments,
        address firstMinter,
        address signerContract
    ) external payable returns (PremintTypes.PremintResult memory);

    function getContractWithAdditionalAdminsAddress(PremintTypes.ContractCreationConfig calldata contractConfig)
        external
        view
        returns (address);
}

interface ICreator1155 {
    function mint(
        address minter,
        uint256 tokenId,
        uint256 quantity,
        address[] calldata rewardsRecipients,
        bytes calldata minterArguments
    ) external payable;
}

interface IProtocolRewards {
    function balanceOf(address account) external view returns (uint256);
    function withdraw(address to, uint256 amount) external;
    function deposit(address to, bytes4 why, string calldata comment) external payable;
    function depositBatch(
        address[] calldata recipients,
        uint256[] calldata amounts,
        bytes4[] calldata reasons,
        string calldata comment
    ) external payable;
}
