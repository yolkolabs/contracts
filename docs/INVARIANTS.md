# Invariants and admin powers

What the deployed contracts guarantee, and who can change what. Written from the source in `src/`; where this text and the code differ, **the code wins** (please open an issue). The contracts are **not audited**.

Tags such as `D91`, `P35` or `S42` in code comments refer to internal design notes that are not published; the behavior they point to is described here and in the source.

## Who can change what

The contracts have no upgrade path and no admin-controlled `delegatecall`. The only proxies are EIP-1167 clones (collections, custody wallets) of fixed, immutable implementations. A fix ships as a new set of contracts, and older sets keep working.

| Role | Holder on Base today | Can | Cannot |
|---|---|---|---|
| `YolkoRegistry.owner` | The deployer EOA `0x86ee…E78A` (two-step ownership transfer; `renounceOwnership` is disabled) | `setStock`: allow a stock (needs a feed, 8 decimals, `maxSlippageBps` ≤ 500) or clear its feed (stops new conversions: backing then waits, it is never locked); disallowing only blocks *new* collections from picking that stock. `setMinter`: the minter allowed to call `registerWithSig`; it is unset on Base and only the L0 1155 premint path uses it. | Touch any collection, any custody wallet or any user funds; change the terms of an existing collection. |
| Treasury Safe `0xa11a…48B8` (Safe 1.5.0, 2 owners, threshold 2) | Immutable in `YolkoMinter.treasury` and `Redeemer.feeSink` | Receives the whole mint fee; is the initial `Redeemer.airdropAdmin` (may add stock to existing NFTs through `topUpStockOf`; may hand the role on or set it to 0 = off) and the initial `YolkoMinter.feeWaiverAdmin` (decides which creators may create fee-free collections; may hand the role on or set it to 0 = list frozen). | Move a holder's stock, pause redemption, or change a collection. |
| Collection creator | Per collection | Chooses the terms at create (price, supply, window, backing and royalty rates, stocks, optional holder rules, optional reveal); receives royalty and the creator share of backing through the Redeemer. `DropController.setOwner` changes only the marketplace "display owner" and grants no rights. | Change any term after create (terms are fixed), mint outside `YolkoMinter`, sell, or reach another creator's custody wallet. |
| `YolkoMinter` | Immutable minter of every collection | The only caller of `YolkoDrop.mint`. | Mint without taking the payment first. |
| Redeemer | Immutable of every collection | The only caller of `YolkoDrop.burn`, and only for a token it holds. | Burn a token it does not hold. There is no holder burn. |

`DropController.createDrop*` is open to any caller: create access is not a list. A collection's visibility in the Yolko app is a separate, off-chain choice.

## Fees

- **Mint fee: 0.000777 ETH per NFT** (`YolkoMinter.MINT_FEE`), **all of it to the Treasury**. No referral, creator or backing share; free and priced collections pay the same.
- A creator on `YolkoMinter.feeWaiverOf` (set by `feeWaiverAdmin`) may create a collection with no mint fee; that choice is fixed in the sale. Read the fee from `feeOf(drop, qty)` or from `StockMinted.fee`, never from a constant.
- Royalty: a collection's royalty is at most 1000 bps (`MAX_ROYALTY_BPS`); **10% of each royalty** (`R3_BPS = 1000`) goes to the protocol, none of the mint price.

## What an NFT holds

- The price is fixed in USDC (`priceUsdc`, 6 decimals; `0` is a free collection). A mint is paid in USDC or ETH (never in stock) and buys stock **in the same transaction**: exact-input `priceUsdc × qty` USDC into the collection's stock (ETH is first swapped to USDC). The payer is always `msg.sender`.
- Protection on every mint: `minStockOut`, the ETH budget, and a per-leg floor from the stock's price feed (`StockConverter.stockFloor`; on a stale feed the floor is the last price minus 500 bps). A group that would land below the floor falls back to USDC held as backing. A free collection swaps nothing and starts with zero backing.
- Backing per token is `mintStockOf[drop][id]` (the stock bought for that mint, scaled by `backingBps`) plus its share of royalty backing plus any Treasury airdrop (`topUpStockOf`). The rates are chosen by the creator at create and never change. There is no public top-up.
- Custody: stock sits in one `RedeemerWallet` per creator; the ledger is the `Redeemer`, and `booked[creator][stock]` is checked against the wallet balance on every credit.
- **Redeem does not swap.** Redeeming (transfer the NFT to its collection's `Redeemer`) burns it and pays its stock out as it is. If a transfer fails (a blocked address, a paused token), the amount is booked as `claimableStock` for **the same address only**. A plain burn or `transferFrom` leaves the backing to the creator.
- Royalty backing waits on the royalty payee as ETH/USDC until `harvestAndConvert` turns it into stock; if conversion fails it simply keeps waiting.
- **Claim never locks funds:** a stale feed, a closed market, slippage, a cap or a pause make the amount fall back to USDC or to `claimable*` balances; nothing is stranded.
- Stocks are B20 tokens with **8 decimals**; only stocks the registry allows (needs a verified feed) can back a collection; an unknown stock reverts (fail closed). A collection is backed by 1 to 16 stocks fixed at create; token id `N` holds `stocks[(N-1) % k]`.

## Collection limits (every collection)

- Hard cap: 1 ≤ supply ≤ 1000 (`MAX_SUPPLY`). No open editions.
- Sale window: 60 s ≤ `duration` ≤ 30 days, counted from opening (`MIN_DURATION`, `MAX_DURATION`). No unlimited sales.
- Metadata is locked: one image and one JSON per NFT under `metadataURIBase`; no renderer, no metadata setter on the collection or the controller.
- A collection's only minter is the immutable `YolkoMinter`; no other mint or role path exists on the collection or on `DropController`.

## Reveal (collections created with `createDropRevealed`)

- A token's card (`positionOf`) is unknown at mint: its target block is the next block, and the card is drawn from that block's hash out of the remaining pool of the token's stock class, so `(position-1) % k == (id-1) % k`. Before that, `tokenURI` is `base + "hidden"`.
- Opening is strictly in mint order and its result does not depend on the caller, the timing or the gas. A position is written once. The target block changes only when its hash is no longer readable. A mint never reverts because of reveal (a mint opens at most 10 earlier tokens and stops on a gas reserve).
- Stock, backing and royalty payee are bound to the token id; reveal is not on the money path. Off-chain readers take the card from `TokenRevealed` / `positionOf`, never from the id.

## Holder rules (optional, fixed at create, `YolkoMinter.rulesOf`)

- *Access*: the minter must hold a balance of a given ERC-20 or ERC-721 at mint time (`NotHolder`).
- *Bonus*: one extra allowance of N per ERC-721 token id per collection, claimed once with `claimBonus`; the bonus raises the wallet limit and does not widen the sale window.
- The creator's token is untrusted: it is read with a `staticcall` and a gas cap.

## Treasury and deployment

- `YolkoMinter.treasury` and `Redeemer.feeSink` are constructor immutables; a wrong address would be permanent, so the deploy script reads every wiring twice (`DeployV1.verifyDeployed`).
- Addresses and creation transactions: `deployments/8453.json`. Compare the deployed code with your own build: see the README.
