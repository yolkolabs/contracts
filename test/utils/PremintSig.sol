// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {PremintTypes} from "../../src/interfaces/IL0.sol";

/// EIP-712 premint signature, V2. Constants copied from ZoraCreator1155Attribution
/// (Sourcify input of the pinned impl); if they drift every premint test fails.
library PremintSig {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    bytes32 internal constant TYPE_HASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant TOKEN_DOMAIN_V2 = keccak256(
        "TokenCreationConfig(string tokenURI,uint256 maxSupply,uint64 maxTokensPerAddress,uint96 pricePerToken,uint64 mintStart,uint64 mintDuration,uint32 royaltyBPS,address payoutRecipient,address fixedPriceMinter,address createReferral)"
    );
    bytes32 internal constant ATTRIBUTION_DOMAIN_V2 = keccak256(
        "CreatorAttribution(TokenCreationConfig tokenConfig,uint32 uid,uint32 version,bool deleted)TokenCreationConfig(string tokenURI,uint256 maxSupply,uint64 maxTokensPerAddress,uint96 pricePerToken,uint64 mintStart,uint64 mintDuration,uint32 royaltyBPS,address payoutRecipient,address fixedPriceMinter,address createReferral)"
    );

    function encode(PremintTypes.TokenCreationConfigV2 memory t, uint32 uid)
        internal
        pure
        returns (PremintTypes.PremintConfigEncoded memory)
    {
        return PremintTypes.PremintConfigEncoded({
            uid: uid,
            version: 0,
            deleted: false,
            tokenConfig: abi.encode(t),
            premintConfigVersion: PremintTypes.HASHED_VERSION_2
        });
    }

    function sign(uint256 pk, address collection, PremintTypes.PremintConfigEncoded memory enc)
        internal
        view
        returns (bytes memory)
    {
        PremintTypes.TokenCreationConfigV2 memory t = abi.decode(enc.tokenConfig, (PremintTypes.TokenCreationConfigV2));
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
        bytes32 domain = keccak256(
            abi.encode(TYPE_HASH, keccak256("Preminter"), PremintTypes.HASHED_VERSION_2, block.chainid, collection)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }
}
