#!/usr/bin/env bash
# This script handles signing material; disable inherited tracing before any
# deployment settings or secrets are expanded into debug output.
set +x
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."

: "${SEPOLIA_RPC_URL:?Set SEPOLIA_RPC_URL to a Sepolia JSON-RPC endpoint}"

if [[ -z "${SEPOLIA_RPC_URL//[[:space:]]/}" ]]; then
  echo "Refusing deployment: SEPOLIA_RPC_URL must not contain only whitespace." >&2
  exit 1
fi

EXPECTED_TEST_WALLET="0xcc57e262d591d9d93ccafff1fc65d01a753dd82d"
POOL="0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951"
SWAP_ROUTER_02="0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E"

SIGNING_TMP_DIR=""
KEYSTORE_FILE=""
KEYSTORE_PASSWORD_FILE=""
PUBLICATION_TMP_DIR=""
RECORD_TMP=""
PENDING_TMP=""
PUBLICATION_ACTIVE=0
RECORD_REPLACEMENT_IN_PROGRESS=0

if [[ -n "${SEPOLIA_PENDING_DEPLOYMENT_FILE:-}" ]]; then
  PENDING_DEPLOYMENT_FILE="$SEPOLIA_PENDING_DEPLOYMENT_FILE"
elif [[ -n "${SEPOLIA_DEPLOYMENT_RECORD:-}" ]]; then
  PENDING_DEPLOYMENT_FILE="${SEPOLIA_DEPLOYMENT_RECORD}.pending"
else
  PENDING_DEPLOYMENT_FILE="$SCRIPT_DIR/../deployment-record.json.pending"
fi

PENDING_RESUME=0
TRANSACTION_HASH=""
DEPLOYED_ADDRESS=""
if [[ -L "$PENDING_DEPLOYMENT_FILE" || -e "$PENDING_DEPLOYMENT_FILE" ]]; then
  if [[ -L "$PENDING_DEPLOYMENT_FILE" || ! -f "$PENDING_DEPLOYMENT_FILE" ]]; then
    echo "Refusing deployment: the pending transaction path is not a regular file: $PENDING_DEPLOYMENT_FILE" >&2
    exit 1
  fi
  PENDING_LINES=()
  if ! mapfile -t PENDING_LINES < "$PENDING_DEPLOYMENT_FILE"; then
    echo "Refusing deployment: the pending transaction could not be read." >&2
    exit 1
  fi
  if [[ "${#PENDING_LINES[@]}" -ne 1 ||
    ! "${PENDING_LINES[0]}" =~ ^0x[[:xdigit:]]{64}$ ]]; then
    echo "Refusing deployment: the pending transaction state is invalid." >&2
    exit 1
  fi
  TRANSACTION_HASH="${PENDING_LINES[0]}"
  PENDING_RESUME=1
  unset SEPOLIA_TEST_WALLET_PRIVATE_KEY SIGNING_PRIVATE_KEY
else
  : "${SEPOLIA_TEST_WALLET_PRIVATE_KEY:?Set the Replit secret for the Sepolia test wallet}"
  SIGNING_PRIVATE_KEY="$SEPOLIA_TEST_WALLET_PRIVATE_KEY"
  export -n SIGNING_PRIVATE_KEY
  unset SEPOLIA_TEST_WALLET_PRIVATE_KEY
fi

cleanup_temporary_files() {
  if [[ -n "$RECORD_TMP" ]]; then
    rm -f -- "$RECORD_TMP"
  fi
  if [[ -n "$PENDING_TMP" ]]; then
    rm -f -- "$PENDING_TMP"
  fi
  if [[ -n "$PUBLICATION_TMP_DIR" ]]; then
    rm -rf -- "$PUBLICATION_TMP_DIR"
  fi
  if [[ -n "$SIGNING_TMP_DIR" ]]; then
    rm -rf -- "$SIGNING_TMP_DIR"
  fi
}

handle_publication_signal() {
  local signal_name="$1"
  local exit_status

  case "$signal_name" in
    HUP) exit_status=129 ;;
    INT) exit_status=130 ;;
    TERM) exit_status=143 ;;
    *) exit_status=1 ;;
  esac

  trap - HUP INT TERM
  if [[ "$PUBLICATION_ACTIVE" == "1" ]]; then
    # mv replaces the record atomically. If it completed just before the
    # signal was handled, keep the matching GitHub files instead of rolling
    # them back and leaving the newly committed record out of sync.
    if [[ "$RECORD_REPLACEMENT_IN_PROGRESS" == "1" &&
      -n "$RECORD_TMP" && ! -e "$RECORD_TMP" &&
      -f "${SEPOLIA_DEPLOYMENT_RECORD:-}" ]]; then
      PUBLICATION_ACTIVE=0
    elif ! rollback_github_publication; then
      echo "Deployment results were not published: interrupted publication could not be fully rolled back." >&2
    fi
  fi
  echo "Deployment results were not published: interrupted by $signal_name." >&2
  exit "$exit_status"
}

trap 'handle_publication_signal HUP' HUP
trap 'handle_publication_signal INT' INT
trap 'handle_publication_signal TERM' TERM
trap cleanup_temporary_files EXIT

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

if [[ "$PENDING_RESUME" -eq 0 ]]; then
  ORIGINAL_UMASK="$(umask)"
  umask 077
  if ! SIGNING_TMP_DIR="$(mktemp -d)"; then
    echo "Refusing deployment: could not create a temporary signing directory." >&2
    exit 1
  fi
  KEYSTORE_DIR="$SIGNING_TMP_DIR/keystores"
  KEYSTORE_FILE="$KEYSTORE_DIR/sepolia-test-wallet"
  KEYSTORE_PASSWORD_FILE="$SIGNING_TMP_DIR/keystore-password"
  if ! mkdir -m 700 -- "$KEYSTORE_DIR"; then
    echo "Refusing deployment: could not prepare a temporary signing keystore." >&2
    exit 1
  fi
  unset KEYSTORE_PASSWORD
  if ! KEYSTORE_PASSWORD="$(openssl rand -hex 32)"; then
    echo "Refusing deployment: could not generate a temporary keystore password." >&2
    exit 1
  fi
  if ! printf '%s\n' "$KEYSTORE_PASSWORD" > "$KEYSTORE_PASSWORD_FILE"; then
    echo "Refusing deployment: could not save the temporary keystore password." >&2
    exit 1
  fi
  chmod 600 -- "$KEYSTORE_PASSWORD_FILE"
  umask "$ORIGINAL_UMASK"

  if printf '%s\n%s\n%s\n' \
    "$SIGNING_PRIVATE_KEY" "$KEYSTORE_PASSWORD" "$KEYSTORE_PASSWORD" |
    SEPOLIA_KEYSTORE_DIR="$KEYSTORE_DIR" \
      env -u SIGNING_PRIVATE_KEY -u SEPOLIA_TEST_WALLET_PRIVATE_KEY \
        timeout 30s script -qefc \
          'cast wallet import sepolia-test-wallet --interactive --keystore-dir "$SEPOLIA_KEYSTORE_DIR"' \
          /dev/null > /dev/null 2>&1; then
    :
  else
    KEYSTORE_IMPORT_STATUS=$?
    unset SIGNING_PRIVATE_KEY KEYSTORE_PASSWORD
    echo "Refusing deployment: could not prepare the temporary signing keystore." >&2
    exit "$KEYSTORE_IMPORT_STATUS"
  fi
  unset KEYSTORE_PASSWORD

  if DEPLOYER="$(
    cast wallet address \
      --keystore "$KEYSTORE_FILE" \
      --password-file "$KEYSTORE_PASSWORD_FILE" 2>/dev/null |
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

  PENDING_DIR="$(dirname -- "$PENDING_DEPLOYMENT_FILE")"
  if ! mkdir -p -- "$PENDING_DIR"; then
    echo "Refusing deployment: the pending transaction directory could not be created." >&2
    exit 1
  fi
  if [[ -L "$PENDING_DEPLOYMENT_FILE" || -e "$PENDING_DEPLOYMENT_FILE" ]]; then
    echo "Refusing deployment: a pending transaction appeared before the new deployment could start." >&2
    exit 1
  fi
  if ! PENDING_TMP="$(mktemp "${PENDING_DEPLOYMENT_FILE}.tmp.XXXXXX")"; then
    echo "Refusing deployment: a temporary pending transaction file could not be created." >&2
    exit 1
  fi
  if ! chmod 600 -- "$PENDING_TMP"; then
    echo "Refusing deployment: the temporary pending transaction file could not be protected." >&2
    exit 1
  fi

  echo "Preflight passed. Deploying to Sepolia with the designated test wallet..."
  if DEPLOY_OUTPUT="$(
    forge create \
      --rpc-url "$SEPOLIA_RPC_URL" \
      --keystore "$KEYSTORE_FILE" \
      --password-file "$KEYSTORE_PASSWORD_FILE" \
      --broadcast \
      --color never \
      --constructor-args "$POOL" "$SWAP_ROUTER_02" \
      AaveV3LeverageFlashLoan.sol:AaveV3LeverageFlashLoan 2>&1
  )"; then
    unset SIGNING_PRIVATE_KEY
  else
    DEPLOY_STATUS=$?
    SAFE_DEPLOY_OUTPUT="${DEPLOY_OUTPUT//"$SIGNING_PRIVATE_KEY"/[REDACTED]}"
    unset SIGNING_PRIVATE_KEY
    printf '%s\n' "$SAFE_DEPLOY_OUTPUT" >&2
    echo "Deployment command failed with status $DEPLOY_STATUS." >&2
    exit "$DEPLOY_STATUS"
  fi

  mapfile -t TRANSACTION_HASHES < <(
    sed -n 's/^Transaction hash: //p' <<< "$DEPLOY_OUTPUT"
  )
  if [[ "${#TRANSACTION_HASHES[@]}" -eq 0 ]]; then
    echo "Deployment failed verification: forge create did not report a transaction hash." >&2
    exit 1
  fi
  TRANSACTION_HASH="${TRANSACTION_HASHES[0]}"
  for CANDIDATE_TRANSACTION_HASH in "${TRANSACTION_HASHES[@]}"; do
    if [[ "${CANDIDATE_TRANSACTION_HASH,,}" != "${TRANSACTION_HASH,,}" ]]; then
      echo "Deployment failed verification: forge create reported conflicting transaction hashes." >&2
      exit 1
    fi
  done
  if [[ ! "$TRANSACTION_HASH" =~ ^0x[[:xdigit:]]{64}$ ]]; then
    echo "Deployment failed verification: forge create did not report a valid transaction hash." >&2
    exit 1
  fi
  if ! printf '%s\n' "$TRANSACTION_HASH" > "$PENDING_TMP"; then
    echo "Deployment failed verification: the pending transaction could not be saved." >&2
    exit 1
  fi
  if ! mv -- "$PENDING_TMP" "$PENDING_DEPLOYMENT_FILE"; then
    echo "Deployment failed verification: the pending transaction could not be saved." >&2
    exit 1
  fi
  PENDING_TMP=""
  printf '%s\n' "$DEPLOY_OUTPUT"

  mapfile -t DEPLOYED_ADDRESSES < <(
    sed -n 's/^Deployed to: //p' <<< "$DEPLOY_OUTPUT"
  )
  if [[ "${#DEPLOYED_ADDRESSES[@]}" -eq 0 ]]; then
    echo "Deployment failed verification: forge create did not report a contract address." >&2
    exit 1
  fi
  DEPLOYED_ADDRESS="${DEPLOYED_ADDRESSES[0]}"
  for CANDIDATE_ADDRESS in "${DEPLOYED_ADDRESSES[@]}"; do
    if [[ "${CANDIDATE_ADDRESS,,}" != "${DEPLOYED_ADDRESS,,}" ]]; then
      echo "Deployment failed verification: forge create reported conflicting contract addresses." >&2
      exit 1
    fi
  done
  if [[ ! "$DEPLOYED_ADDRESS" =~ ^0x[[:xdigit:]]{40}$ ]]; then
    echo "Deployment failed verification: forge create did not report a valid contract address." >&2
    exit 1
  fi
else
  echo "Resuming verification for pending Sepolia transaction $TRANSACTION_HASH."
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
RECEIPT_MAX_ATTEMPTS=4
RECEIPT_RETRY_DELAY_SECONDS=3
RECEIPT_COMMAND_TIMEOUT_SECONDS=10
RECEIPT_LOOKUP_SUCCEEDED=0
RECEIPT=""
for ((RECEIPT_ATTEMPT = 1; RECEIPT_ATTEMPT <= RECEIPT_MAX_ATTEMPTS; RECEIPT_ATTEMPT++)); do
  if RECEIPT="$(
    timeout "${RECEIPT_COMMAND_TIMEOUT_SECONDS}s" \
      cast receipt "$TRANSACTION_HASH" \
      --rpc-url "$SEPOLIA_RPC_URL" \
      --confirmations 1 \
      --json 2>&1
  )"; then
    RECEIPT_LOOKUP_SUCCEEDED=1
    break
  fi
  if (( RECEIPT_ATTEMPT < RECEIPT_MAX_ATTEMPTS )); then
    echo "Receipt not available on attempt $RECEIPT_ATTEMPT/$RECEIPT_MAX_ATTEMPTS; retrying in $RECEIPT_RETRY_DELAY_SECONDS seconds." >&2
    sleep "$RECEIPT_RETRY_DELAY_SECONDS"
  fi
done
if [[ "$RECEIPT_LOOKUP_SUCCEEDED" -ne 1 ]]; then
  printf '%s\n' "$RECEIPT" >&2
  echo "Deployment failed verification: no confirmed receipt was available for $TRANSACTION_HASH after $RECEIPT_MAX_ATTEMPTS attempts." >&2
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
  { [[ -n "$DEPLOYED_ADDRESS" ]] &&
    [[ "${RECEIPT_ADDRESS,,}" != "${DEPLOYED_ADDRESS,,}" ]]; }; then
  echo "Deployment failed verification: the receipt contract address did not match the deployed address." >&2
  exit 1
fi
DEPLOYED_ADDRESS="$RECEIPT_ADDRESS"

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

CONTRACT_ARTIFACT="out/AaveV3LeverageFlashLoan.sol/AaveV3LeverageFlashLoan.json"
if [[ ! -f "$CONTRACT_ARTIFACT" ]]; then
  echo "Deployment failed verification: the Foundry contract artifact is missing." >&2
  exit 1
fi
if ! IMMUTABLE_REFERENCE_COUNT="$(
  jq -er '.deployedBytecode.immutableReferences | length' "$CONTRACT_ARTIFACT"
)"; then
  echo "Deployment failed verification: immutable references could not be read from the Foundry artifact." >&2
  exit 1
fi
if [[ "$IMMUTABLE_REFERENCE_COUNT" != "2" ]] ||
  ! jq -e '
    [.abi[] | select(.type == "function") | .name] as $functions |
    ($functions | index("aavePool")) != null and
    ($functions | index("swapRouter")) != null
  ' "$CONTRACT_ARTIFACT" > /dev/null; then
  echo "Deployment failed verification: the Foundry artifact has an unsupported immutable layout." >&2
  exit 1
fi

if EXPECTED_RUNTIME_CODE="$(
  forge inspect \
    --color never \
    AaveV3LeverageFlashLoan.sol:AaveV3LeverageFlashLoan \
    deployedBytecode 2>&1
)"; then
  :
else
  printf '%s\n' "$EXPECTED_RUNTIME_CODE" >&2
  echo "Deployment failed verification: the expected runtime code could not be read from Foundry." >&2
  exit 1
fi

if ! python3 - "$EXPECTED_RUNTIME_CODE" "$RUNTIME_CODE" "$CONTRACT_ARTIFACT" <<'PY'
import json
import re
import sys

expected_hex, actual_hex, artifact_path = sys.argv[1:]
bytecode_pattern = re.compile(r"0x(?:[0-9a-fA-F]{2})+\Z")
if not bytecode_pattern.fullmatch(expected_hex) or not bytecode_pattern.fullmatch(actual_hex):
    print("Deployment failed verification: expected or on-chain runtime code was malformed.", file=sys.stderr)
    sys.exit(1)

expected = bytearray.fromhex(expected_hex[2:])
actual = bytearray.fromhex(actual_hex[2:])
if len(expected) != len(actual):
    print("Deployment failed verification: runtime code did not match the expected Foundry build.", file=sys.stderr)
    sys.exit(1)

try:
    with open(artifact_path, encoding="utf-8") as artifact_file:
        artifact = json.load(artifact_file)
    immutable_references = artifact["deployedBytecode"]["immutableReferences"]
    link_references = artifact["deployedBytecode"].get("linkReferences", {})
except (OSError, KeyError, TypeError, json.JSONDecodeError) as error:
    print(f"Deployment failed verification: bytecode reference metadata was invalid: {error}.", file=sys.stderr)
    sys.exit(1)

def validate_reference_groups(reference_groups, label):
    if not isinstance(reference_groups, dict):
        raise ValueError(f"{label} must be an object")
    for library_or_immutable, references in reference_groups.items():
        if not isinstance(references, list):
            raise ValueError(f"{label} references for {library_or_immutable} must be an array")
        for reference in references:
            start = reference.get("start") if isinstance(reference, dict) else None
            length = reference.get("length") if isinstance(reference, dict) else None
            if (
                not isinstance(start, int)
                or isinstance(start, bool)
                or not isinstance(length, int)
                or isinstance(length, bool)
                or start < 0
                or length < 1
                or start + length > len(expected)
            ):
                raise ValueError(f"{label} contains an out-of-range bytecode reference")

try:
    validate_reference_groups(immutable_references, "immutable")
    validate_reference_groups(link_references, "library")
except ValueError as error:
    print(f"Deployment failed verification: {error}.", file=sys.stderr)
    sys.exit(1)

# Immutable values are inserted by the constructor. Ignore only those slots in
# the byte-for-byte comparison; the public getters are checked against the
# constructor arguments below. Linked library addresses remain part of the
# exact comparison because Forge resolves them when producing expected_hex.
for references in immutable_references.values():
    for reference in references:
        start = reference["start"]
        end = start + reference["length"]
        expected[start:end] = b"\0" * reference["length"]
        actual[start:end] = b"\0" * reference["length"]

if expected != actual:
    print("Deployment failed verification: runtime code did not match the expected Foundry build.", file=sys.stderr)
    sys.exit(1)
PY
then
  exit 1
fi

verify_immutable_address() {
  local getter="$1"
  local expected_address="${2,,}"
  local immutable_name="$3"
  local actual_address

  if actual_address="$(
    cast call "$RECEIPT_ADDRESS" "$getter()(address)" \
      --rpc-url "$SEPOLIA_RPC_URL" 2>&1
  )"; then
    :
  else
    printf '%s\n' "$actual_address" >&2
    echo "Deployment failed verification: could not read the $immutable_name constructor value at $RECEIPT_ADDRESS." >&2
    exit 1
  fi
  if [[ ! "$actual_address" =~ ^0x[[:xdigit:]]{40}$ ]]; then
    echo "Deployment failed verification: the $immutable_name constructor value was not a valid address." >&2
    exit 1
  fi
  if [[ "${actual_address,,}" != "$expected_address" ]]; then
    echo "Deployment failed verification: the $immutable_name constructor value did not match the expected deployment argument." >&2
    exit 1
  fi
}

verify_immutable_address aavePool "$POOL" "Aave pool"
verify_immutable_address swapRouter "$SWAP_ROUTER_02" "swap router"

if RUNTIME_CODE_HASH="$(cast keccak "$RUNTIME_CODE" 2>&1)"; then
  :
else
  RUNTIME_CODE_HASH_STATUS=$?
  echo "Deployment failed verification: could not hash the confirmed runtime code." >&2
  exit "$RUNTIME_CODE_HASH_STATUS"
fi
if [[ ! "$RUNTIME_CODE_HASH" =~ ^0x[[:xdigit:]]{64}$ ]]; then
  echo "Deployment failed verification: the confirmed runtime code hash was invalid." >&2
  exit 1
fi
RUNTIME_CODE_HASH="${RUNTIME_CODE_HASH,,}"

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
    --arg runtime_code_hash "$RUNTIME_CODE_HASH" \
    --arg run_id "$RUN_ID" \
    --arg commit_sha "$COMMIT_SHA" \
    --arg verified_at "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
    '{
      schema_version: 1,
      chain_id: $chain_id,
      contract_address: $contract_address,
      transaction_hash: $transaction_hash,
      runtime_code_hash: $runtime_code_hash,
      run_id: (if $run_id == "" then null else $run_id end),
      commit_sha: (if $commit_sha == "" then null else $commit_sha end),
      verified_at: $verified_at
    }' > "$RECORD_TMP"; then
    echo "Deployment results were not published: the deployment record could not be prepared." >&2
    exit 1
  fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  if ! printf 'chain_id=%s\ncontract_address=%s\ntransaction_hash=%s\nruntime_code_hash=%s\n' \
    "$POST_DEPLOY_CHAIN_ID" "$RECEIPT_ADDRESS" "$TRANSACTION_HASH" \
    "$RUNTIME_CODE_HASH" > "$OUTPUT_STAGE"; then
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
    echo "- **Runtime code Keccak-256:** \`$RUNTIME_CODE_HASH\`"
  } > "$SUMMARY_STAGE"; then
    echo "Deployment results were not published: the GitHub step summary could not be prepared." >&2
    exit 1
  fi
  if ! SUMMARY_STATE="$(capture_publication_target_state "$GITHUB_STEP_SUMMARY" "step summary")"; then
    exit 1
  fi
fi

PUBLICATION_ACTIVE=1

if [[ -n "${GITHUB_OUTPUT:-}" ]] &&
  ! cat "$OUTPUT_STAGE" >> "$GITHUB_OUTPUT" 2>"$PUBLICATION_TMP_DIR/output-write-error"; then
  echo "Deployment results were not published: writing GitHub step outputs failed for: $GITHUB_OUTPUT" >&2
  if [[ -s "$PUBLICATION_TMP_DIR/output-write-error" ]]; then
    cat "$PUBLICATION_TMP_DIR/output-write-error" >&2
  fi
  rollback_github_publication || true
  PUBLICATION_ACTIVE=0
  exit 1
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] &&
  ! cat "$SUMMARY_STAGE" >> "$GITHUB_STEP_SUMMARY" 2>"$PUBLICATION_TMP_DIR/summary-write-error"; then
  echo "Deployment results were not published: writing the GitHub step summary failed for: $GITHUB_STEP_SUMMARY" >&2
  if [[ -s "$PUBLICATION_TMP_DIR/summary-write-error" ]]; then
    cat "$PUBLICATION_TMP_DIR/summary-write-error" >&2
  fi
  rollback_github_publication || true
  PUBLICATION_ACTIVE=0
  exit 1
fi

if [[ -n "$RECORD_TMP" ]]; then
  RECORD_REPLACEMENT_IN_PROGRESS=1
  if ! mv -- "$RECORD_TMP" "$SEPOLIA_DEPLOYMENT_RECORD"; then
    echo "Deployment results were not published: saving the deployment record failed for: $SEPOLIA_DEPLOYMENT_RECORD" >&2
    rollback_github_publication || true
    PUBLICATION_ACTIVE=0
    exit 1
  fi
  RECORD_REPLACEMENT_IN_PROGRESS=0
fi
RECORD_TMP=""
PUBLICATION_ACTIVE=0

if [[ -L "$PENDING_DEPLOYMENT_FILE" || ! -f "$PENDING_DEPLOYMENT_FILE" ]] ||
  ! rm -f -- "$PENDING_DEPLOYMENT_FILE"; then
  echo "Deployment results were published, but the pending transaction state could not be cleared." >&2
  exit 1
fi

echo "Deployment confirmed on Sepolia: $RECEIPT_ADDRESS (transaction $TRANSACTION_HASH)."
