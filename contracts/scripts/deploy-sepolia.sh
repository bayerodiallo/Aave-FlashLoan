#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."

: "${SEPOLIA_RPC_URL:?Set SEPOLIA_RPC_URL to a Sepolia JSON-RPC endpoint}"
: "${SEPOLIA_TEST_WALLET_PRIVATE_KEY:?Set the Replit secret for the Sepolia test wallet}"

EXPECTED_TEST_WALLET="0xcc57e262d591d9d93ccafff1fc65d01a753dd82d"
POOL="0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951"
SWAP_ROUTER_02="0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E"

CHAIN_ID="$(cast chain-id --rpc-url "$SEPOLIA_RPC_URL")"
if [[ "$CHAIN_ID" != "11155111" ]]; then
  echo "Refusing deployment: RPC chain ID is $CHAIN_ID, expected Sepolia (11155111)." >&2
  exit 1
fi

DEPLOYER="$(
  cast wallet address --private-key "$SEPOLIA_TEST_WALLET_PRIVATE_KEY" |
    tr '[:upper:]' '[:lower:]'
)"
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

FOUNDRY_PROFILE=sepolia forge test "${FORGE_TEST_ARGS[@]}"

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
  printf '%s\n' "$DEPLOY_OUTPUT" >&2
  echo "Deployment command failed with status $DEPLOY_STATUS." >&2
  exit "$DEPLOY_STATUS"
fi

DEPLOYED_ADDRESS="$(
  sed -nE 's/^Deployed to: (0x[[:xdigit:]]{40})$/\1/p' <<< "$DEPLOY_OUTPUT" |
    tail -n 1
)"
TRANSACTION_HASH="$(
  sed -nE 's/^Transaction hash: (0x[[:xdigit:]]{64})$/\1/p' <<< "$DEPLOY_OUTPUT" |
    tail -n 1
)"
if [[ -z "$DEPLOYED_ADDRESS" || -z "$TRANSACTION_HASH" ]]; then
  echo "Deployment failed verification: forge create did not report a contract address and transaction hash." >&2
  exit 1
fi

POST_DEPLOY_CHAIN_ID="$(cast chain-id --rpc-url "$SEPOLIA_RPC_URL")"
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
if [[ ! "$RUNTIME_CODE" =~ ^0x[[:xdigit:]]+$ ]] ||
  [[ "${RUNTIME_CODE,,}" == "0x" ]]; then
  echo "Deployment failed verification: no runtime code exists at $RECEIPT_ADDRESS on Sepolia." >&2
  exit 1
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
