#!/usr/bin/env bash
# Writes the Tier A allowlist (script/config/stocks.<chainId>.json) into a deployed
# YolkoRegistry. Separate from DeployV1 because setStock calls the B20's
# decimals(), a native precompile forge cannot execute (F25): here every setStock
# is simulated with eth_call on the real node first, then sent, then read back.
#
#   script/apply-allowlist.sh <chainId> <registry>            # simulate only (default)
#   script/apply-allowlist.sh <chainId> <registry> --send     # send + read back
#
# Env: OWNER (registry owner, the deployer EOA), CAST_WALLET_ARGS for --send, ALLOWLIST_CONFIG (tests)
# (e.g. "--ledger"), RPC_URL required (never printed, it may carry a key). Same value rules as DeployV1.loadStocks:
# 0 = unset -> abort before any transaction. Entries already equal on chain are skipped.
set -euo pipefail

CHAIN="${1:?chainId}"; REG="${2:?registry}"; MODE="${3:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CFG="${ALLOWLIST_CONFIG:-$ROOT/script/config/stocks.$CHAIN.json}"  # override: tests only
: "${OWNER:?OWNER (registry owner) required}"

case "$CHAIN" in
  8453) RPC="${RPC_URL:?set RPC_URL to a Base mainnet RPC}" ;;
  84532) RPC="${RPC_URL:?set RPC_URL to a Base Sepolia RPC}" ;;
  *) echo "allowlist_abort reason=unknown_chain chain=$CHAIN" >&2; exit 2 ;;
esac
[[ -f "$CFG" ]] || { echo "allowlist_abort reason=no_config path=$CFG" >&2; exit 2; }
[[ "$MODE" == "" || "$MODE" == "--send" ]] || { echo "allowlist_abort reason=bad_mode mode=$MODE" >&2; exit 2; }

lc() { tr '[:upper:]' '[:lower:]'; }

# Chain and ownership checks before anything else.
got_chain="$(cast chain-id --rpc-url "$RPC")"
[[ "$got_chain" == "$CHAIN" ]] || { echo "allowlist_abort reason=rpc_chain want=$CHAIN got=$got_chain" >&2; exit 2; }
[[ "$(jq -r .chainId "$CFG")" == "$CHAIN" ]] || { echo "allowlist_abort reason=config_chain" >&2; exit 2; }
owner="$(cast call "$REG" "owner()(address)" --rpc-url "$RPC" | lc)"
[[ "$owner" == "$(echo "$OWNER" | lc)" ]] || { echo "allowlist_abort reason=not_owner owner=$owner" >&2; exit 2; }

n="$(jq '.stocks | length' "$CFG")"
echo "allowlist_start chain=$CHAIN registry=$REG entries=$n mode=${MODE:-simulate}"

# Pass 1: value checks for every entry (abort before any transaction).
for ((i = 0; i < n; i++)); do
  e="$(jq -c ".stocks[$i]" "$CFG")"
  sym="$(jq -r .symbol <<<"$e")"
  for f in token feed tier maxSlippageBps maxClaimUSDC; do
    v="$(jq -r ".$f // \"\"" <<<"$e")"
    if [[ -z "$v" || "$v" == "0" || "$v" == "0x0000000000000000000000000000000000000000" ]]; then
      echo "allowlist_abort reason=unset symbol=$sym field=$f" >&2; exit 3
    fi
  done
  slip="$(jq -r .maxSlippageBps <<<"$e")"
  (( slip <= 500 )) || { echo "allowlist_abort reason=bad_value symbol=$sym field=maxSlippageBps" >&2; exit 3; }
done
dups="$(jq -r '[.stocks[].token | ascii_downcase] | group_by(.) | map(select(length > 1)) | length' "$CFG")"
[[ "$dups" == "0" ]] || { echo "allowlist_abort reason=duplicate_token" >&2; exit 3; }

# Pass 2: simulate (and with --send: send + read back) each entry.
SIG="setStock(address,(bool,uint8,uint16,uint128,address))"
READ="allowedStocks(address)(bool,uint8,uint16,uint128,address)"
for ((i = 0; i < n; i++)); do
  e="$(jq -c ".stocks[$i]" "$CFG")"
  sym="$(jq -r .symbol <<<"$e")"; token="$(jq -r .token <<<"$e")"; feed="$(jq -r .feed <<<"$e")"
  tier="$(jq -r .tier <<<"$e")"; slip="$(jq -r .maxSlippageBps <<<"$e")"; cap="$(jq -r .maxClaimUSDC <<<"$e")"
  want="true $tier $slip $cap $(echo "$feed" | lc)"
  read_back() { cast call "$REG" "$READ" "$token" --rpc-url "$RPC" | awk '{print $1}' | lc | paste -sd' ' -; }

  if [[ "$(read_back)" == "$want" ]]; then
    echo "allowlist_skip symbol=$sym reason=already_set"; continue
  fi
  tuple="(true,$tier,$slip,$cap,$feed)"
  # eth_call on the real node runs the B20 precompile (decimals() == 8 check).
  cast call --from "$OWNER" "$REG" "$SIG" "$token" "$tuple" --rpc-url "$RPC" >/dev/null \
    || { echo "allowlist_abort reason=simulation_reverted symbol=$sym token=$token" >&2; exit 4; }
  echo "allowlist_simulated symbol=$sym token=$token slip_bps=$slip cap_usdc6=$cap"
  [[ "$MODE" == "--send" ]] || continue

  # shellcheck disable=SC2086  # CAST_WALLET_ARGS is a flag list by design
  tx="$(cast send --from "$OWNER" "$REG" "$SIG" "$token" "$tuple" --rpc-url "$RPC" ${CAST_WALLET_ARGS:-} --json | jq -r .transactionHash)"
  got="$(read_back)"
  [[ "$got" == "$want" ]] || { echo "allowlist_abort reason=readback_mismatch symbol=$sym tx=$tx want='$want' got='$got'" >&2; exit 5; }
  echo "allowlist_sent symbol=$sym chain=$CHAIN tx=$tx"
done
echo "allowlist_done chain=$CHAIN registry=$REG entries=$n mode=${MODE:-simulate}"
