#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."

: "${SEPOLIA_RPC_URL:?Set SEPOLIA_RPC_URL to a Sepolia JSON-RPC endpoint}"
: "${SEPOLIA_TEST_WALLET_PRIVATE_KEY:?Set the Replit secret for the Sepolia test wallet}"

EXPECTED_TEST_WALLET="0xcc57e262d591d9d93ccafff1fc65d01a753dd82d"
POOL="0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951"
SWAP_ROUTER_02="0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E"

if CHAIN_ID="$(cast chain-id --rpc-url "$SEPOLIA_RPC_URL")"; then
  :
else
  CHAIN_ID_STATUS=$?
  echo "Refusing deployment: could not read the initial RPC chain ID (lookup exited with status $CHAIN_ID_STATUS)." >&2
  exit "$CHAIN_ID_STATUS"
fi
if [[ "$CHAIN_ID" != "11155111" ]]; then
  echo "Refusing deployment: RPC chain ID is $CHAIN_ID, expected Sepolia (11155111)." >&2
  exit 1
fi

if DEPLOYER="$(
  cast wallet address --private-key "$SEPOLIA_TEST_WALLET_PRIVATE_KEY" 2>/dev/null |
    tr '[:upper:]' '[:lower:]'
)"; then
  :
else
  WALLET_LOOKUP_STATUS=$?
  echo "Refusing deployment: could not check the designated Sepolia test wallet (lookup exited with status $WALLET_LOOKUP_STATUS)." >&2
  exit "$WALLET_LOOKUP_STATUS"
fi
if [[ "$DEPLOYER" != "$EXPECTED_TEST_WALLET" ]]; then
  echo "Refusing deployment: signer is not the designated Sepolia test wallet." >&2
  exit 1
fi

echo "Running the historical regression and current Sepolia liquidity preflight..."
FORGE_TEST_ARGS=(
  --match-path
  'integration/AaveV3LeverageFlashLoanSepolia.t.sol'
)

# Replit provides solc directly; CI runners may let Foundry download the
# version selected from the Solidity pragmas instead.
if SOLC_BIN="$(command -v solc)"; then
  FORGE_TEST_ARGS+=(--use "$SOLC_BIN")
fi

if env -u SEPOLIA_TEST_WALLET_PRIVATE_KEY \
  FOUNDRY_PROFILE=sepolia forge test "${FORGE_TEST_ARGS[@]}"; then
  :
else
  PREFLIGHT_STATUS=$?
  echo "Preflight failed with status $PREFLIGHT_STATUS." >&2
  exit "$PREFLIGHT_STATUS"
fi

echo "Preflight passed. Deploying to Sepolia with the designated test wallet..."
if DEPLOY_OUTPUT="$(
  forge create \
    --rpc-url "$SEPOLIA_RPC_URL" \
    --private-key "$SEPOLIA_TEST_WALLET_PRIVATE_KEY" \
    --broadcast \
    --color never \
    --constructor-args "$POOL" "$SWAP_ROUTER_02" \
    AaveV3LeverageFlashLoan.sol:AaveV3LeverageFlashLoan 2>&1
)"; then
  printf '%s\n' "$DEPLOY_OUTPUT"
else
  DEPLOY_STATUS=$?
  SAFE_DEPLOY_OUTPUT="${DEPLOY_OUTPUT//"$SEPOLIA_TEST_WALLET_PRIVATE_KEY"/[REDACTED]}"
  printf '%s\n' "$SAFE_DEPLOY_OUTPUT" >&2
  echo "Deployment command failed with status $DEPLOY_STATUS." >&2
  exit "$DEPLOY_STATUS"
fi

mapfile -t DEPLOYED_ADDRESSES < <(
  sed -n 's/^Deployed to: //p' <<< "$DEPLOY_OUTPUT"
)
mapfile -t TRANSACTION_HASHES < <(
  sed -n 's/^Transaction hash: //p' <<< "$DEPLOY_OUTPUT"
)
if [[ "${#DEPLOYED_ADDRESSES[@]}" -eq 0 ||
  "${#TRANSACTION_HASHES[@]}" -eq 0 ]]; then
  echo "Deployment failed verification: forge create did not report a contract address and transaction hash." >&2
  exit 1
fi
DEPLOYED_ADDRESS="${DEPLOYED_ADDRESSES[0]}"
for CANDIDATE_ADDRESS in "${DEPLOYED_ADDRESSES[@]}"; do
  if [[ "${CANDIDATE_ADDRESS,,}" != "${DEPLOYED_ADDRESS,,}" ]]; then
    echo "Deployment failed verification: forge create reported conflicting contract addresses." >&2
    exit 1
  fi
done
TRANSACTION_HASH="${TRANSACTION_HASHES[0]}"
for CANDIDATE_TRANSACTION_HASH in "${TRANSACTION_HASHES[@]}"; do
  if [[ "${CANDIDATE_TRANSACTION_HASH,,}" != "${TRANSACTION_HASH,,}" ]]; then
    echo "Deployment failed verification: forge create reported conflicting transaction hashes." >&2
    exit 1
  fi
done
if [[ ! "$DEPLOYED_ADDRESS" =~ ^0x[[:xdigit:]]{40}$ ]]; then
  echo "Deployment failed verification: forge create did not report a valid contract address." >&2
  exit 1
fi
if [[ ! "$TRANSACTION_HASH" =~ ^0x[[:xdigit:]]{64}$ ]]; then
  echo "Deployment failed verification: forge create did not report a valid transaction hash." >&2
  exit 1
fi

if POST_DEPLOY_CHAIN_ID="$(cast chain-id --rpc-url "$SEPOLIA_RPC_URL")"; then
  :
else
  POST_DEPLOY_CHAIN_ID_STATUS=$?
  echo "Deployment failed verification: could not read the RPC chain ID after deployment." >&2
  exit "$POST_DEPLOY_CHAIN_ID_STATUS"
fi
if [[ "$POST_DEPLOY_CHAIN_ID" != "11155111" ]]; then
  echo "Deployment failed verification: RPC chain ID is $POST_DEPLOY_CHAIN_ID, expected Sepolia (11155111)." >&2
  exit 1
fi

echo "Checking the Sepolia deployment transaction receipt..."
if ! RECEIPT="$(
  cast receipt "$TRANSACTION_HASH" \
    --rpc-url "$SEPOLIA_RPC_URL" \
    --confirmations 1 \
    --json 2>&1
)"; then
  printf '%s\n' "$RECEIPT" >&2
  echo "Deployment failed verification: no confirmed receipt was available for $TRANSACTION_HASH." >&2
  exit 1
fi

if ! jq -e 'type == "object"' <<< "$RECEIPT" > /dev/null 2>&1; then
  echo "Deployment failed verification: transaction receipt was not a valid JSON object." >&2
  exit 1
fi

RECEIPT_TRANSACTION_HASH="$(jq -r '.transactionHash // empty' <<< "$RECEIPT")"
if [[ "${RECEIPT_TRANSACTION_HASH,,}" != "${TRANSACTION_HASH,,}" ]]; then
  echo "Deployment failed verification: the receipt transaction hash did not match the transaction reported by Forge." >&2
  exit 1
fi

RECEIPT_STATUS="$(jq -r 'if .status == null then "" else (.status | tostring | ascii_downcase) end' <<< "$RECEIPT")"
RECEIPT_ADDRESS="$(jq -r '.contractAddress // empty' <<< "$RECEIPT")"
if [[ "$RECEIPT_STATUS" != "0x1" && "$RECEIPT_STATUS" != "1" ]]; then
  echo "Deployment failed verification: transaction receipt status was '${RECEIPT_STATUS:-missing}'." >&2
  exit 1
fi
if [[ ! "$RECEIPT_ADDRESS" =~ ^0x[[:xdigit:]]{40}$ ]] ||
  [[ "${RECEIPT_ADDRESS,,}" != "${DEPLOYED_ADDRESS,,}" ]]; then
  echo "Deployment failed verification: the receipt contract address did not match the deployed address." >&2
  exit 1
fi

echo "Checking runtime code at $RECEIPT_ADDRESS on Sepolia..."
if ! RUNTIME_CODE="$(cast code "$RECEIPT_ADDRESS" --rpc-url "$SEPOLIA_RPC_URL" 2>&1)"; then
  printf '%s\n' "$RUNTIME_CODE" >&2
  echo "Deployment failed verification: could not read runtime code for $RECEIPT_ADDRESS." >&2
  exit 1
fi
if [[ ! "$RUNTIME_CODE" =~ ^0x([[:xdigit:]]{2})+$ ]]; then
  echo "Deployment failed verification: no runtime code exists at $RECEIPT_ADDRESS on Sepolia." >&2
  exit 1
fi

PUBLICATION_TMP_DIR=""
RECORD_TMP=""
cleanup_publication_files() {
  if [[ -n "$RECORD_TMP" ]]; then
    rm -f -- "$RECORD_TMP"
  fi
  if [[ -n "$PUBLICATION_TMP_DIR" ]]; then
    rm -rf -- "$PUBLICATION_TMP_DIR"
  fi
}
trap cleanup_publication_files EXIT

if ! PUBLICATION_TMP_DIR="$(mktemp -d)"; then
  echo "Deployment results were not published: temporary files could not be created." >&2
  exit 1
fi

OUTPUT_STAGE="$PUBLICATION_TMP_DIR/github-output"
SUMMARY_STAGE="$PUBLICATION_TMP_DIR/github-summary"
OUTPUT_STATE="missing"
SUMMARY_STATE="missing"

capture_publication_target_state() {
  local target="$1"
  local label="$2"

  if [[ -L "$target" ]] || { [[ -e "$target" ]] && [[ ! -f "$target" ]]; }; then
    echo "Deployment results were not published: the GitHub $label path is not a regular file: $target" >&2
    return 1
  fi
  if [[ -e "$target" ]]; then
    local target_size
    if ! target_size="$(stat -c '%s' -- "$target")"; then
      echo "Deployment results were not published: the GitHub $label size could not be read: $target" >&2
      return 1
    fi
    printf 'present:%s' "$target_size"
  else
    printf 'missing'
  fi
}

restore_publication_target() {
  local target="$1"
  local state="$2"
  local label="$3"

  if [[ "$state" == "missing" ]]; then
    if [[ -e "$target" ]] && ! rm -f -- "$target"; then
      echo "Could not remove the partial GitHub $label file: $target" >&2
      return 1
    fi
  elif ! truncate -s "${state#present:}" -- "$target"; then
    echo "Could not restore the previous GitHub $label file: $target" >&2
    return 1
  fi
}

rollback_github_publication() {
  local failed=0

  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    restore_publication_target "$GITHUB_STEP_SUMMARY" "$SUMMARY_STATE" "step summary" || failed=1
  fi
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    restore_publication_target "$GITHUB_OUTPUT" "$OUTPUT_STATE" "step output" || failed=1
  fi
  return "$failed"
}

if [[ -n "${SEPOLIA_DEPLOYMENT_RECORD:-}" ]]; then
  RUN_ID="${GITHUB_RUN_ID:-}"
  COMMIT_SHA="${GITHUB_SHA:-}"
  if [[ -z "$RUN_ID" && -z "$COMMIT_SHA" ]]; then
    echo "Deployment results were not published: no run ID or commit SHA was available to tag the record." >&2
    exit 1
  fi

  RECORD_DIR="$(dirname -- "$SEPOLIA_DEPLOYMENT_RECORD")"
  if ! mkdir -p -- "$RECORD_DIR"; then
    echo "Deployment results were not published: the deployment record directory could not be created: $RECORD_DIR" >&2
    exit 1
  fi
  if [[ -L "$SEPOLIA_DEPLOYMENT_RECORD" ]] ||
    { [[ -e "$SEPOLIA_DEPLOYMENT_RECORD" ]] && [[ ! -f "$SEPOLIA_DEPLOYMENT_RECORD" ]]; }; then
    echo "Deployment results were not published: the deployment record path is not a regular file: $SEPOLIA_DEPLOYMENT_RECORD" >&2
    exit 1
  fi

  if ! RECORD_TMP="$(mktemp "${SEPOLIA_DEPLOYMENT_RECORD}.tmp.XXXXXX")"; then
    echo "Deployment results were not published: a temporary deployment record could not be created." >&2
    exit 1
  fi
  if ! jq -n \
    --arg chain_id "$POST_DEPLOY_CHAIN_ID" \
    --arg contract_address "$RECEIPT_ADDRESS" \
    --arg transaction_hash "$TRANSACTION_HASH" \
    --arg run_id "$RUN_ID" \
    --arg commit_sha "$COMMIT_SHA" \
    --arg verified_at "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
    '{
      schema_version: 1,
      chain_id: $chain_id,
      contract_address: $contract_address,
      transaction_hash: $transaction_hash,
      run_id: (if $run_id == "" then null else $run_id end),
      commit_sha: (if $commit_sha == "" then null else $commit_sha end),
      verified_at: $verified_at
    }' > "$RECORD_TMP"; then
    echo "Deployment results were not published: the deployment record could not be prepared." >&2
    exit 1
  fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  if ! printf 'chain_id=%s\ncontract_address=%s\ntransaction_hash=%s\n' \
    "$POST_DEPLOY_CHAIN_ID" "$RECEIPT_ADDRESS" "$TRANSACTION_HASH" > "$OUTPUT_STAGE"; then
    echo "Deployment results were not published: GitHub step outputs could not be prepared." >&2
    exit 1
  fi
  if ! OUTPUT_STATE="$(capture_publication_target_state "$GITHUB_OUTPUT" "step output")"; then
    exit 1
  fi
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  if ! {
    echo "## Sepolia deployment verified"
    echo
    echo "- **Chain ID:** \`11155111\`"
    echo "- **Contract address:** \`$RECEIPT_ADDRESS\`"
    echo "- **Transaction:** [\`$TRANSACTION_HASH\`](https://sepolia.etherscan.io/tx/$TRANSACTION_HASH)"
  } > "$SUMMARY_STAGE"; then
    echo "Deployment results were not published: the GitHub step summary could not be prepared." >&2
    exit 1
  fi
  if ! SUMMARY_STATE="$(capture_publication_target_state "$GITHUB_STEP_SUMMARY" "step summary")"; then
    exit 1
  fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]] &&
  ! cat "$OUTPUT_STAGE" >> "$GITHUB_OUTPUT" 2>"$PUBLICATION_TMP_DIR/output-write-error"; then
  echo "Deployment results were not published: writing GitHub step outputs failed for: $GITHUB_OUTPUT" >&2
  if [[ -s "$PUBLICATION_TMP_DIR/output-write-error" ]]; then
    cat "$PUBLICATION_TMP_DIR/output-write-error" >&2
  fi
  rollback_github_publication || true
  exit 1
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] &&
  ! cat "$SUMMARY_STAGE" >> "$GITHUB_STEP_SUMMARY" 2>"$PUBLICATION_TMP_DIR/summary-write-error"; then
  echo "Deployment results were not published: writing the GitHub step summary failed for: $GITHUB_STEP_SUMMARY" >&2
  if [[ -s "$PUBLICATION_TMP_DIR/summary-write-error" ]]; then
    cat "$PUBLICATION_TMP_DIR/summary-write-error" >&2
  fi
  rollback_github_publication || true
  exit 1
fi

if [[ -n "$RECORD_TMP" ]] &&
  ! mv -- "$RECORD_TMP" "$SEPOLIA_DEPLOYMENT_RECORD"; then
  echo "Deployment results were not published: saving the deployment record failed for: $SEPOLIA_DEPLOYMENT_RECORD" >&2
  rollback_github_publication || true
  exit 1
fi
RECORD_TMP=""

echo "Deployment confirmed on Sepolia: $RECEIPT_ADDRESS (transaction $TRANSACTION_HASH)."
