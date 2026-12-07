# L0: Zora 1155 set, deployed unchanged (D9, D10, D11)

The 721 is not Zora code since D91 (`contracts/src/YolkoDrop.sol`); its L0 set,
patch pipeline and Sourcify inputs were removed.

These 11 contracts are Zora's code, compiled from **Zora's own Sourcify
standard-JSON inputs** for their live Base deployments, never from a checkout.
Only constructor/initializer arguments are ours. Evidence:
`(internal doc)` (F10, F11, F19: 11/11 identical outside
immutables, library links and CBOR metadata).

```sh
cd contracts/l0
python3 -I tools/fetch_sourcify.py   # re-pin inputs (rewrites inputs/LOCK; review the diff)
python3 -I tools/build.py            # refuses to build if inputs/ differs from LOCK
python3 -I tools/compare.py          # vs Zora's Base deploys via BASE_RPC_URL; exit 1 on any code diff
python3 -I tools/compare.py --rpc <url> --target Name=0x… …   # vs our own deploy
```

Deploy: `contracts/script/DeployL0_1155.s.sol` (re-reads every wired address and
impl immutable; reverts on mismatch). `UpgradeGate.initialize` is an unguarded
initializer in a separate transaction: read `owner()` before deploying the impl.

## Licenses

Of 151 distinct source files, 149 are MIT. Two are **AGPL-3.0-only**, from
solmate, compiled into `ZoraCreator1155FactoryImpl` and used by the
deterministic (premint) create path:

- `solmate/src/utils/CREATE3.sol`
- `solmate/src/utils/Bytes32AddressLib.sol`

They are used unmodified, and their source is published with the verified
contracts. The decision to use them as-is is D11 (2026-11-17). This note is not
legal advice.
