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

if [[ -n "${SEPOLIA_DEPLOYMENT_RECORD:-}" ]]; then
  RUN_ID="${GITHUB_RUN_ID:-}"
  COMMIT_SHA="${GITHUB_SHA:-}"
  if [[ -z "$RUN_ID" && -z "$COMMIT_SHA" ]]; then
    echo "Deployment verification succeeded, but no run ID or commit SHA was available to tag the record." >&2
    exit 1
  fi

  RECORD_DIR="$(dirname -- "$SEPOLIA_DEPLOYMENT_RECORD")"
  mkdir -p -- "$RECORD_DIR"
  RECORD_TMP="$(mktemp "${SEPOLIA_DEPLOYMENT_RECORD}.tmp.XXXXXX")"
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
    rm -f -- "$RECORD_TMP"
    echo "Deployment verification succeeded, but the deployment record could not be created." >&2
    exit 1
  fi
  if ! mv -- "$RECORD_TMP" "$SEPOLIA_DEPLOYMENT_RECORD"; then
    rm -f -- "$RECORD_TMP"
    echo "Deployment verification succeeded, but the deployment record could not be saved." >&2
    exit 1
  fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    printf 'chain_id=%s\n' "$POST_DEPLOY_CHAIN_ID"
    printf 'contract_address=%s\n' "$RECEIPT_ADDRESS"
    printf 'transaction_hash=%s\n' "$TRANSACTION_HASH"
  } >> "$GITHUB_OUTPUT"
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## Sepolia deployment verified"
    echo
    echo "- **Chain ID:** \`11155111\`"
    echo "- **Contract address:** \`$RECEIPT_ADDRESS\`"
    echo "- **Transaction:** [\`$TRANSACTION_HASH\`](https://sepolia.etherscan.io/tx/$TRANSACTION_HASH)"
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo "Deployment confirmed on Sepolia: $RECEIPT_ADDRESS (transaction $TRANSACTION_HASH)."
