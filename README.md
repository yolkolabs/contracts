# yolkolabs/contracts

The smart contracts of [Yolko](https://yolko.xyz): NFT collections on Base where every NFT holds real tokenized stock. The price is fixed in USDC, each mint buys stock in the same transaction, and redeeming the NFT pays that stock out.

> **The contracts are not audited.** They are deployed on Base mainnet, are not upgradeable, and are used at your own risk. Nothing here is investment advice. Stock tokens are not offered in the United States.

## Deployment (Base mainnet, chain 8453)

| Contract | Address |
|---|---|
| DropController | [`0x2A826bF19Ced1DF8c2fe065FFd4AD99A6c7252c2`](https://basescan.org/address/0x2A826bF19Ced1DF8c2fe065FFd4AD99A6c7252c2#code) |
| YolkoMinter | [`0x452CB3D0322804DFbd4A093CC783C87FE591465e`](https://basescan.org/address/0x452CB3D0322804DFbd4A093CC783C87FE591465e#code) |
| Redeemer | [`0xAA90A8571D86B7f2Db8abeb90D72E59C34558639`](https://basescan.org/address/0xAA90A8571D86B7f2Db8abeb90D72E59C34558639#code) |
| YolkoRegistry | [`0x7b07B5200BE3EF74d76148671a8593961Db7A73B`](https://basescan.org/address/0x7b07B5200BE3EF74d76148671a8593961Db7A73B#code) |
| YolkoDrop (implementation) | [`0xceA107663dAC3845A0B6Bd352D1Bf97eE376741b`](https://basescan.org/address/0xceA107663dAC3845A0B6Bd352D1Bf97eE376741b#code) |
| StockConverter | [`0x9403F50460286d7Ca009EFE7Eeac3de723528294`](https://basescan.org/address/0x9403F50460286d7Ca009EFE7Eeac3de723528294#code) |
| RedeemerWallet (implementation) | [`0xad34C56B571aD67907C5451f096e114F168f6E5b`](https://basescan.org/address/0xad34C56B571aD67907C5451f096e114F168f6E5b#code) |
| ProtocolRewards (Zora, unchanged) | [`0xF49253453eB09d589B7d54Ac30546d149f5A409A`](https://basescan.org/address/0xF49253453eB09d589B7d54Ac30546d149f5A409A#code) |
| YolkoBuyback | [`0x6c703Db2120aF5992eADAA5C5889FDC511dFABd3`](https://basescan.org/address/0x6c703Db2120aF5992eADAA5C5889FDC511dFABd3#code) |

Blocks and creation transactions are in [`deployments/8453.json`](deployments/8453.json). The seven original Yolko contracts are verified on Basescan and Sourcify (exact match, checked 2026-12-08). See [`docs/INVARIANTS.md`](docs/INVARIANTS.md) for contract roles and guarantees.

YolkoBuyback launched separately at Base block 72,013,336. It receives the Yolko marketplace fee of 1% in USDC and can receive the Treasury's forwarded share of royalties. The Treasury Safe owns the contract and can recover tokens. Its designated keeper can spend up to 1,000 USDC per buyback with at least one hour between buybacks. Each successful buyback sends the purchased YOLKO to the burn address.

## Layout

| Path | What |
|---|---|
| `src/` | The contracts that are deployed (this directory is byte-identical to the source of the mainnet deploy). |
| `test/` | Unit, invariant and fork tests (`test/fork` needs an RPC). |
| `script/` | `DeployV1.s.sol` (the deploy and its on-chain re-read), `apply-allowlist.sh`, stock config per chain. |
| `l0/` | Zora's ProtocolRewards and 1155 contracts, compiled **unchanged** from Zora's own Sourcify inputs; see [`l0/README.md`](l0/README.md) (two files are AGPL-3.0-only). |
| `scripts/verify-deployed-bytecode.mts` | Compares deployed code with your own build. |

## Build and test

```sh
git clone --recurse-submodules https://github.com/yolkolabs/contracts
cd contracts
forge build                                   # via-IR is on in foundry.toml, as deployed
forge test --no-match-path 'test/fork/*'      # unit and invariant tests
BASE_FORK=true BASE_RPC_URL=<archive Base RPC> forge test --match-path 'test/fork/*'   # fork tests (they skip silently without BASE_FORK)
```

Use Foundry with solc 0.8.28 (the toolchain downloads it). Fork tests pin historical blocks (`test/fixtures/fork-blocks.json`), so the RPC must serve archive state; they read `BASE_RPC_URL` and `BASE_SEPOLIA_RPC_URL` from the environment.

## Check the deployed code yourself

Build, then compare each deployed contract's runtime code with the artifact. Immutable slots and the metadata hash are masked; the rest must be equal.

```sh
forge build
npx tsx scripts/verify-deployed-bytecode.mts --rpc https://mainnet.base.org \
  YolkoRegistry=0x7b07B5200BE3EF74d76148671a8593961Db7A73B \
  Redeemer=0xAA90A8571D86B7f2Db8abeb90D72E59C34558639 \
  StockConverter=0x9403F50460286d7Ca009EFE7Eeac3de723528294 \
  YolkoDrop=0xceA107663dAC3845A0B6Bd352D1Bf97eE376741b \
  YolkoMinter=0x452CB3D0322804DFbd4A093CC783C87FE591465e \
  DropController=0x2A826bF19Ced1DF8c2fe065FFd4AD99A6c7252c2 \
  RedeemerWallet=0xad34C56B571aD67907C5451f096e114F168f6E5b \
  YolkoBuyback=0x6c703Db2120aF5992eADAA5C5889FDC511dFABd3
```

Every line must end in `body_equal=true`. A legacy (non via-IR) build does not match.

## Notes

- Tags and references in code comments (`D91`, `P35`, `S42`, `PRD §…`, `packages/sdk/…`) point to internal design notes and code that are not published; `src/` is kept byte-identical to what was deployed, so its comments are not edited.
- **Release numbers belong to this repository.** The Base v1 stack was deployed on 2026-12-07 and the separate Buyback contract was deployed on 2026-12-18. Use the latest release. v1.0.0 and v1.0.1 were superseded to correct packaging.
- Not every contract of the team's repository is here: only what is deployed on mainnet.
- This repository is a mirror of Yolko's private source repository, published at each release; the release commit message carries the source commit. Issues and pull requests are welcome; accepted changes are carried into the source repository (see [CONTRIBUTING](https://github.com/yolkolabs/.github/blob/main/CONTRIBUTING.md)). Report vulnerabilities as in [SECURITY](https://github.com/yolkolabs/.github/blob/main/SECURITY.md).
- Documentation: [yolko.xyz/protocol](https://yolko.xyz/protocol), [yolko.xyz/developers](https://yolko.xyz/developers).

MIT licensed; see `LICENSE`.
