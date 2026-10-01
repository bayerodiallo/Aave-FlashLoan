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
forge create \
  --rpc-url "$SEPOLIA_RPC_URL" \
  --private-key "$SEPOLIA_TEST_WALLET_PRIVATE_KEY" \
  --broadcast \
  --constructor-args "$POOL" "$SWAP_ROUTER_02" \
  AaveV3LeverageFlashLoan.sol:AaveV3LeverageFlashLoan