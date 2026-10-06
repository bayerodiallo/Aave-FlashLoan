#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_SCRIPT="$SCRIPT_DIR/deploy-sepolia.sh"
WORKFLOW_FILE="$SCRIPT_DIR/../../.github/workflows/deploy-sepolia.yml"
TEMP_DIR="$(mktemp -d)"
STUB_BIN="$TEMP_DIR/bin"
mkdir -p "$STUB_BIN"
trap 'rm -rf "$TEMP_DIR"' EXIT

cat > "$STUB_BIN/cast" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1-}" == "keccak" ]]; then
  printf 'cast keccak <runtime-code>\n' >> "$TEST_CALL_LOG"
else
  printf 'cast %s\n' "$*" >> "$TEST_CALL_LOG"
fi
if [[ -v SEPOLIA_TEST_WALLET_PRIVATE_KEY || -v SIGNING_PRIVATE_KEY ]]; then
  echo "cast inherited signing key" >&2
  exit 2
fi
case "${1-}" in
  keccak)
    if [[ "$#" -ne 2 || "$2" != "$TEST_RUNTIME_CODE" ]]; then
      echo "cast keccak did not receive the confirmed runtime bytes" >&2
      exit 2
    fi
    printf 'cast keccak runtime-code-bytes=%s\n' "$(((${#2} - 2) / 2))" >> "$TEST_CALL_LOG"
    if [[ "$TEST_RUNTIME_HASH_STATUS" -ne 0 ]]; then
      echo "simulated runtime-code hash failure" >&2
      exit "$TEST_RUNTIME_HASH_STATUS"
    fi
    runtime_code_hash="$("$TEST_REAL_CAST" keccak "$2")"
    printf '%s\n' "$runtime_code_hash" > "$TEST_RUNTIME_HASH_OUTPUT"
    printf '%s\n' "${TEST_RUNTIME_HASH_OUTPUT_OVERRIDE:-$runtime_code_hash}"
    ;;
  chain-id)
    if [[ "$(grep -c '^cast chain-id' "$TEST_CALL_LOG")" -gt 1 ]]; then
      if [[ "$TEST_POST_DEPLOY_CHAIN_ID_STATUS" -ne 0 ]]; then
        echo "simulated post-deployment chain-id RPC failure" >&2
        exit "$TEST_POST_DEPLOY_CHAIN_ID_STATUS"
      fi
      printf '%s\n' "$TEST_POST_DEPLOY_CHAIN_ID"
    else
      if [[ "$TEST_CHAIN_ID_STATUS" -ne 0 ]]; then
        echo "simulated chain-id RPC failure" >&2
        exit "$TEST_CHAIN_ID_STATUS"
      fi
      printf '%s\n' "$TEST_CHAIN_ID"
    fi
    ;;
  wallet)
    if [[ "${2-}" == "import" ]]; then
      if [[ "${3-}" != "sepolia-test-wallet" ||
        ! " $* " == *" --interactive "* ]]; then
        echo "Unexpected cast wallet import command: $*" >&2
        exit 2
      fi
      if [[ -v SEPOLIA_TEST_WALLET_PRIVATE_KEY ]]; then
        echo "cast wallet import inherited signing key" >&2
        exit 2
      fi
      if [[ -v SIGNING_PRIVATE_KEY ]]; then
        echo "cast wallet import inherited shell signing key" >&2
        exit 2
      fi
      read -r imported_key || {
        echo "cast wallet import received no stdin key" >&2
        exit 2
      }
      read -r imported_password || {
        echo "cast wallet import received no stdin password" >&2
        exit 2
      }
      read -r confirmed_password || {
        echo "cast wallet import received no stdin password confirmation" >&2
        exit 2
      }
      if [[ "$imported_key" != "$TEST_PRIVATE_KEY" ||
        -z "$imported_password" ||
        "$imported_password" != "$confirmed_password" ]]; then
        echo "cast wallet import received unexpected stdin values" >&2
        exit 2
      fi
      if [[ "$TEST_KEYSTORE_IMPORT_STATUS" -ne 0 ]]; then
        echo "simulated keystore-import failure: $TEST_PRIVATE_KEY"
        echo "simulated keystore-import failure: $TEST_PRIVATE_KEY" >&2
        exit "$TEST_KEYSTORE_IMPORT_STATUS"
      fi
      : > "$TEST_KEYSTORE_IMPORT_STDIN_OK"
      exit 0
    fi
    if [[ "${2-}" != "address" ]]; then
      echo "Unexpected cast wallet command: $*" >&2
      exit 2
    fi
    if [[ "$TEST_WALLET_ADDRESS_STATUS" -ne 0 ]]; then
      if [[ "$TEST_WALLET_ADDRESS_STDOUT_ERROR_MODE" == "stdout-only" ]]; then
        echo "simulated wallet-address lookup failure: $TEST_PRIVATE_KEY"
        : > "$TEST_WALLET_ADDRESS_STDOUT_ERROR_MARKER"
      else
        echo "simulated wallet-address lookup failure: $TEST_PRIVATE_KEY"
        echo "simulated wallet-address lookup failure: $TEST_PRIVATE_KEY" >&2
      fi
      exit "$TEST_WALLET_ADDRESS_STATUS"
    fi
    printf '%s\n' "$TEST_SIGNER"
    ;;
  receipt)
    receipt_attempt="$(grep -c '^cast receipt ' "$TEST_CALL_LOG")"
    if [[ "$receipt_attempt" -le "${TEST_RECEIPT_DELAYED_LOOKUPS:-0}" ]]; then
      echo "transaction receipt not found" >&2
      exit 1
    fi
    if [[ "$TEST_RECEIPT_RESULT" == "malformed" ]]; then
      printf '{ this is not valid JSON\n'
      exit 0
    fi
    if [[ "$TEST_RECEIPT_RESULT" != "success" ]]; then
      echo "transaction receipt not found" >&2
      exit 1
    fi
    if [[ "$TEST_RECEIPT_STATUS_MODE" == "missing" ]]; then
      printf '{"transactionHash":"%s","contractAddress":"%s"}\n' \
        "$TEST_RECEIPT_TRANSACTION_HASH" "$TEST_RECEIPT_ADDRESS"
      exit 0
    fi
    if [[ "$TEST_RECEIPT_STATUS_MODE" == "malformed" ]]; then
      printf '{"transactionHash":"%s","status":"pending","contractAddress":"%s"}\n' \
        "$TEST_RECEIPT_TRANSACTION_HASH" "$TEST_RECEIPT_ADDRESS"
      exit 0
    fi
    if [[ "$TEST_RECEIPT_STATUS" == "1" ]]; then
      printf '{"transactionHash":"%s","status":1,"contractAddress":"%s"}\n' \
        "$TEST_RECEIPT_TRANSACTION_HASH" "$TEST_RECEIPT_ADDRESS"
      exit 0
    fi
    printf '{"transactionHash":"%s","status":"%s","contractAddress":"%s"}\n' \
      "$TEST_RECEIPT_TRANSACTION_HASH" "$TEST_RECEIPT_STATUS" "$TEST_RECEIPT_ADDRESS"
    ;;
  call)
    case "${3-}" in
      "aavePool()(address)")
        if [[ "$TEST_IMMUTABLE_POOL_STATUS" -ne 0 ]]; then
          echo "simulated immutable pool RPC failure" >&2
          exit "$TEST_IMMUTABLE_POOL_STATUS"
        fi
        printf '%s\n' "$TEST_IMMUTABLE_POOL_RESPONSE"
        ;;
      "swapRouter()(address)")
        if [[ "$TEST_IMMUTABLE_SWAP_ROUTER_STATUS" -ne 0 ]]; then
          echo "simulated immutable swap-router RPC failure" >&2
          exit "$TEST_IMMUTABLE_SWAP_ROUTER_STATUS"
        fi
        printf '%s\n' "$TEST_IMMUTABLE_SWAP_ROUTER_RESPONSE"
        ;;
      *)
        echo "Unexpected cast call signature: ${3-}" >&2
        exit 2
        ;;
    esac
    ;;
  code)
    if [[ "$TEST_RUNTIME_CODE_STATUS" -ne 0 ]]; then
      echo "simulated runtime-code RPC failure" >&2
      exit "$TEST_RUNTIME_CODE_STATUS"
    fi
    printf '%s\n' "$TEST_RUNTIME_CODE"
    ;;
  *)
    echo "Unexpected cast command: $*" >&2
    exit 2
    ;;
esac
STUB

cat > "$STUB_BIN/forge" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

printf 'forge %s\n' "$*" >> "$TEST_CALL_LOG"
case "${1-}" in
  test)
    if [[ -v SEPOLIA_TEST_WALLET_PRIVATE_KEY ]]; then
      echo "forge test received signing key" >> "$TEST_CALL_LOG"
    else
      echo "forge test did not inherit signing key" >> "$TEST_CALL_LOG"
    fi
    if [[ -v SIGNING_PRIVATE_KEY ]]; then
      echo "forge test inherited shell signing key" >&2
      exit 2
    fi
    if [[ "$TEST_FORGE_TEST_STATUS" -ne 0 ]]; then
      echo "simulated forge test failure: no signing key was provided" >&2
    fi
    exit "$TEST_FORGE_TEST_STATUS"
    ;;
  create)
    shift
    printf '%s\n' "$@" > "$TEST_FORGE_CREATE_ARGS_LOG"
    if [[ -v SEPOLIA_TEST_WALLET_PRIVATE_KEY ]]; then
      echo "forge create inherited signing key" >&2
      exit 2
    fi
    if [[ -v SIGNING_PRIVATE_KEY ]]; then
      echo "forge create inherited shell signing key" >&2
      exit 2
    fi
    if [[ "$TEST_FORGE_CREATE_STATUS" -ne 0 ]]; then
      echo "simulated forge create failure: $TEST_PRIVATE_KEY" >&2
      exit "$TEST_FORGE_CREATE_STATUS"
    fi
    printf 'Deployer: %s\n' "$TEST_SIGNER"
    if [[ "$TEST_OMIT_DEPLOYED_ADDRESS" != "1" ]]; then
      printf 'Deployed to: %s\n' "$TEST_DEPLOYED_ADDRESS"
    fi
    if [[ -n "$TEST_EXTRA_DEPLOYED_ADDRESS" ]]; then
      printf 'Deployed to: %s\n' "$TEST_EXTRA_DEPLOYED_ADDRESS"
    fi
    if [[ "$TEST_OMIT_TRANSACTION_HASH" != "1" ]]; then
      printf 'Transaction hash: %s\n' "$TEST_TRANSACTION_HASH"
    fi
    if [[ -n "$TEST_EXTRA_TRANSACTION_HASH" ]]; then
      printf 'Transaction hash: %s\n' "$TEST_EXTRA_TRANSACTION_HASH"
    fi
    ;;
  inspect)
    printf '%s\n' "$TEST_EXPECTED_RUNTIME_CODE"
    ;;
  *)
    echo "Unexpected forge command: $*" >&2
    exit 2
    ;;
esac
STUB

cat > "$STUB_BIN/timeout" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

printf 'timeout %s\n' "$*" >> "$TEST_PROCESS_ARGS_LOG"
exec "$TEST_REAL_TIMEOUT" "$@"
STUB

cat > "$STUB_BIN/script" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

printf 'script %s\n' "$*" >> "$TEST_PROCESS_ARGS_LOG"
if [[ "${1-}" != "-qefc" || "${3-}" != "/dev/null" ]]; then
  echo "Unexpected script command: $*" >&2
  exit 2
fi
exec bash -c "$2"
STUB

chmod +x "$STUB_BIN/cast" "$STUB_BIN/forge" "$STUB_BIN/timeout" "$STUB_BIN/script"

cat > "$STUB_BIN/sleep" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" -ne 1 || "$1" != "3" ]]; then
  echo "Unexpected receipt retry delay: $*" >&2
  exit 2
fi
printf 'sleep %s\n' "$1" >> "$TEST_CALL_LOG"
STUB

chmod +x "$STUB_BIN/sleep"

cat > "$STUB_BIN/cat" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${TEST_CANCEL_GITHUB_WRITE_STAGE:-}" == "output" &&
  "${1-}" == */github-output ]]; then
  "$TEST_REAL_CAT" "$@"
  : > "$TEST_GITHUB_SIGNAL_SENT"
  kill -TERM "$PPID"
  exit 0
fi
if [[ "${TEST_CANCEL_GITHUB_WRITE_STAGE:-}" == "summary" &&
  "${1-}" == */github-summary ]]; then
  "$TEST_REAL_CAT" "$@"
  : > "$TEST_GITHUB_SIGNAL_SENT"
  kill -TERM "$PPID"
  exit 0
fi
if [[ "${TEST_FAIL_GITHUB_WRITE_STAGE:-}" == "output" &&
  "${1-}" == */github-output ]]; then
  "$TEST_REAL_CAT" "$@"
  exit 74
fi
if [[ "${TEST_FAIL_GITHUB_WRITE_STAGE:-}" == "summary" &&
  "${1-}" == */github-summary ]]; then
  "$TEST_REAL_CAT" "$@"
  exit 75
fi
exec "$TEST_REAL_CAT" "$@"
STUB

chmod +x "$STUB_BIN/cat"

cat > "$STUB_BIN/mv" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

destination="${@: -1}"
if [[ "${TEST_FAIL_RECORD_SAVE:-}" == "1" &&
  "$destination" == "${SEPOLIA_DEPLOYMENT_RECORD:-}" ]]; then
  echo "simulated deployment record save failure" >&2
  exit 76
fi
exec "$TEST_REAL_MV" "$@"
STUB

chmod +x "$STUB_BIN/mv"

EXPECTED_SIGNER="0xcc57e262d591d9d93ccafff1fc65d01a753dd82d"
EXPECTED_DEPLOYED_ADDRESS="0x0123456789abcdef0123456789abcdef01234567"
EXPECTED_TRANSACTION_HASH="0x0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
EXPECTED_SEPOLIA_RPC_URL="https://rpc.invalid"
TEST_PRIVATE_KEY="test-only-placeholder-private-key"
EXPECTED_POOL="0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951"
EXPECTED_SWAP_ROUTER_02="0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E"
EXPECTED_DEPLOYED_BYTECODE="$(
  jq -er '.deployedBytecode.object' \
    "$SCRIPT_DIR/../out/AaveV3LeverageFlashLoan.sol/AaveV3LeverageFlashLoan.json"
)"
EXPECTED_RUNTIME_CODE_HASH="$(cast keccak "$EXPECTED_DEPLOYED_BYTECODE")"
LAST_CASE_DIR=""
LAST_EXIT_STATUS=0
LAST_RUNTIME_CODE_HASH=""

for workflow_binding in \
  'id: deploy' \
  'chain_id: ${{ steps.deploy.outputs.chain_id || steps.previous.outputs.chain_id }}' \
  'contract_address: ${{ steps.deploy.outputs.contract_address || steps.previous.outputs.contract_address }}' \
  'transaction_hash: ${{ steps.deploy.outputs.transaction_hash || steps.previous.outputs.transaction_hash }}' \
  'runtime_code_hash: ${{ steps.deploy.outputs.runtime_code_hash || steps.previous.outputs.runtime_code_hash }}' \
  'previous_chain_id: ${{ steps.previous.outputs.chain_id }}' \
  'previous_contract_address: ${{ steps.previous.outputs.contract_address }}' \
  'previous_transaction_hash: ${{ steps.previous.outputs.transaction_hash }}' \
  'previous_runtime_code_hash: ${{ steps.previous.outputs.runtime_code_hash }}' \
  'name: verified-sepolia-deployment' \
  'path: contracts/deployment-record.json' \
  'actions: read' \
  'SEPOLIA_TEST_WALLET_PRIVATE_KEY: ${{ secrets.SEPOLIA_TEST_WALLET_PRIVATE_KEY }}'; do
  if ! grep -Fq -- "$workflow_binding" "$WORKFLOW_FILE"; then
    echo "FAIL: the Sepolia workflow is missing output binding: $workflow_binding" >&2
    exit 1
  fi
done
for workflow_feature in \
  'gh run list' \
  'gh run download' \
  'SEPOLIA_DEPLOYMENT_RECORD: deployment-record.json' \
  'if: steps.deploy.outcome == '\''success'\'' || steps.previous.outputs.recovered == '\''true'\''' \
  'continue-on-error: true' \
  'steps.archive.outcome == '\''failure'\''' \
  'SEPOLIA_VERIFIED_ARCHIVE_FAILURE=' \
  'if: steps.previous.outputs.recovered != '\''true'\''' \
  '.runtime_code_hash == null or' \
  'recover-sepolia-deployment.sh'; do
  if ! grep -Fq -- "$workflow_feature" "$WORKFLOW_FILE"; then
    echo "FAIL: the Sepolia workflow is missing persisted-record behavior: $workflow_feature" >&2
    exit 1
  fi
done

archive_record_dir="$TEMP_DIR/archive-validation"
mkdir -p "$archive_record_dir"
printf '{"schema_version":1,"chain_id":"11155111","contract_address":"%s","transaction_hash":"%s","run_id":"4242"}\n' \
  "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" \
  > "$archive_record_dir/legacy.json"
printf '{"schema_version":1,"chain_id":"11155111","contract_address":"%s","transaction_hash":"%s","runtime_code_hash":"%s","run_id":"4242"}\n' \
  "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" "$EXPECTED_RUNTIME_CODE_HASH" \
  > "$archive_record_dir/current.json"
for archive_record in "$archive_record_dir/legacy.json" "$archive_record_dir/current.json"; do
  if ! jq -e --arg run_id "4242" '
    .schema_version == 1 and
    .chain_id == "11155111" and
    (.run_id == $run_id or .archive_run_id == $run_id) and
    (.contract_address | type == "string" and test("^0x[[:xdigit:]]{40}$")) and
    (.transaction_hash | type == "string" and test("^0x[[:xdigit:]]{64}$")) and
    (.runtime_code_hash == null or
      (.runtime_code_hash | type == "string" and test("^0x[[:xdigit:]]{64}$")))
  ' "$archive_record" > /dev/null; then
    echo "FAIL: the workflow archive reader rejected a valid current or legacy record" >&2
    cat "$archive_record" >&2
    exit 1
  fi
done
echo "PASS: workflow archive validation accepts both current and legacy deployment records"

recovery_case="$TEMP_DIR/recovery"
mkdir -p "$recovery_case"
: > "$recovery_case/outputs.txt"
printf 'deploy\tFail clearly if verified deployment archiving fails\t2026-10-04T12:00:00Z\tSEPOLIA_VERIFIED_ARCHIVE_FAILURE={"schema_version":1,"chain_id":"11155111","contract_address":"%s","transaction_hash":"%s","runtime_code_hash":"%s","run_id":"4242","commit_sha":"abcdef0123456789abcdef0123456789abcdef01","verified_at":"2026-10-04T11:59:00Z"}\n' \
  "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" "$EXPECTED_RUNTIME_CODE_HASH" \
  > "$recovery_case/failed-run.log"
if ! bash "$SCRIPT_DIR/recover-sepolia-deployment.sh" \
  "$recovery_case/failed-run.log" \
  5252 \
  "$recovery_case/outputs.txt" \
  "$recovery_case/deployment-record.json"; then
  echo "FAIL: a verified deployment could not be recovered from an archive-failure log" >&2
  exit 1
fi
for expected in \
  'chain_id=11155111' \
  "contract_address=$EXPECTED_DEPLOYED_ADDRESS" \
  "transaction_hash=$EXPECTED_TRANSACTION_HASH" \
  "runtime_code_hash=$EXPECTED_RUNTIME_CODE_HASH" \
  'run_id=4242' \
  'commit_sha=abcdef0123456789abcdef0123456789abcdef01' \
  'recovered=true'; do
  if ! grep -Fqx -- "$expected" "$recovery_case/outputs.txt"; then
    echo "FAIL: recovered workflow outputs are missing: $expected" >&2
    cat "$recovery_case/outputs.txt" >&2
    exit 1
  fi
done
if ! jq -e \
  --arg address "$EXPECTED_DEPLOYED_ADDRESS" \
  --arg transaction "$EXPECTED_TRANSACTION_HASH" \
  --arg runtime_hash "$EXPECTED_RUNTIME_CODE_HASH" \
  '.schema_version == 1 and .chain_id == "11155111" and
   .contract_address == $address and .transaction_hash == $transaction and
   .runtime_code_hash == $runtime_hash and
   .run_id == "4242" and .archive_run_id == "5252" and
   .commit_sha == "abcdef0123456789abcdef0123456789abcdef01"' \
  "$recovery_case/deployment-record.json" > /dev/null; then
  echo "FAIL: the recovered deployment record did not preserve the verified details and original run" >&2
  cat "$recovery_case/deployment-record.json" >&2
  exit 1
fi
if grep -Fq "$TEST_PRIVATE_KEY" "$recovery_case/deployment-record.json"; then
  echo "FAIL: recovering the archived deployment exposed a signing key" >&2
  exit 1
fi
echo "PASS: a verified deployment is loaded from an archive-failure log without another deployment"

legacy_recovery_case="$recovery_case/legacy"
mkdir -p "$legacy_recovery_case"
: > "$legacy_recovery_case/outputs.txt"
printf 'deploy\tFail clearly if verified deployment archiving fails\t2026-10-04T12:00:00Z\tSEPOLIA_VERIFIED_ARCHIVE_FAILURE={"schema_version":1,"chain_id":"11155111","contract_address":"%s","transaction_hash":"%s","run_id":"4242","commit_sha":"abcdef0123456789abcdef0123456789abcdef01","verified_at":"2026-10-04T11:59:00Z"}\n' \
  "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" \
  > "$legacy_recovery_case/failed-run.log"
if ! bash "$SCRIPT_DIR/recover-sepolia-deployment.sh" \
  "$legacy_recovery_case/failed-run.log" \
  5254 \
  "$legacy_recovery_case/outputs.txt" \
  "$legacy_recovery_case/deployment-record.json"; then
  echo "FAIL: a legacy verified deployment without a runtime hash could not be recovered" >&2
  exit 1
fi
if ! grep -Fqx 'runtime_code_hash=' "$legacy_recovery_case/outputs.txt" ||
  jq -e 'has("runtime_code_hash")' "$legacy_recovery_case/deployment-record.json" > /dev/null; then
  echo "FAIL: recovering a legacy deployment did not preserve its missing runtime hash" >&2
  cat "$legacy_recovery_case/outputs.txt" >&2
  cat "$legacy_recovery_case/deployment-record.json" >&2
  exit 1
fi
echo "PASS: a legacy verified deployment without a runtime hash remains recoverable"

printf 'deploy\tRun deployment\t2026-10-04T12:00:00Z\tDeployment failed before artifact upload\n' \
  > "$recovery_case/no-marker.log"
if bash "$SCRIPT_DIR/recover-sepolia-deployment.sh" \
  "$recovery_case/no-marker.log" \
  5253 \
  "$recovery_case/no-marker-outputs.txt" \
  "$recovery_case/no-marker-record.json"; then
  echo "FAIL: a run without an archive-failure marker was treated as a recoverable deployment" >&2
  exit 1
else
  recovery_status=$?
  if [[ "$recovery_status" -ne 4 ]]; then
    echo "FAIL: a run without an archive-failure marker did not return the distinct no-marker status" >&2
    exit 1
  fi
fi
echo "PASS: a failed run without the archive marker is not mistaken for a verified deployment"

run_deploy_case() {
  local name="$1"
  local chain_id="$2"
  local signer="$3"
  local forge_test_status="$4"
  local receipt_result="${5:-success}"
  local receipt_status="${6:-0x1}"
  local runtime_code="${7:-$EXPECTED_DEPLOYED_BYTECODE}"
  local post_deploy_chain_id="${8:-$chain_id}"
  local receipt_address="${9-$EXPECTED_DEPLOYED_ADDRESS}"
  local forge_create_status="${10:-0}"
  local runtime_code_status="${11:-0}"
  local omit_deployed_address="${12:-0}"
  local omit_transaction_hash="${13:-0}"
  local chain_id_status="${14:-0}"
  local receipt_status_mode="${15:-valid}"
  local wallet_address_status="${16:-0}"
  local deployed_address="${17:-$EXPECTED_DEPLOYED_ADDRESS}"
  local transaction_hash="${18:-$EXPECTED_TRANSACTION_HASH}"
  local post_deploy_chain_id_status="${19:-0}"
  local receipt_transaction_hash="${20:-$EXPECTED_TRANSACTION_HASH}"
  local extra_deployed_address="${21:-}"
  local extra_transaction_hash="${22:-}"
  local immutable_pool="${23:-$EXPECTED_POOL}"
  local immutable_swap_router="${24:-$EXPECTED_SWAP_ROUTER_02}"
  local wallet_address_stdout_error_mode="${TEST_WALLET_ADDRESS_STDOUT_ERROR_MODE:-both}"
  local output_mode="${TEST_PUBLICATION_OUTPUT_MODE:-file}"
  local summary_mode="${TEST_PUBLICATION_SUMMARY_MODE:-file}"
  local output_initial="${TEST_PUBLICATION_OUTPUT_INITIAL:-}"
  local summary_initial="${TEST_PUBLICATION_SUMMARY_INITIAL:-}"
  local keystore_import_status="${TEST_KEYSTORE_IMPORT_STATUS:-0}"
  local signing_key="$TEST_PRIVATE_KEY"
  local -a deploy_command=("$DEPLOY_SCRIPT")
  local case_dir="$TEMP_DIR/$name"
  local pending_file="${TEST_PENDING_FILE_OVERRIDE:-$case_dir/pending-transaction}"
  if [[ "${TEST_RESUME_WITHOUT_SIGNER:-0}" == "1" ]]; then
    signing_key=""
  fi
  if [[ "${TEST_DEPLOY_TRACE:-0}" == "1" ]]; then
    deploy_command=(bash -x "$DEPLOY_SCRIPT")
  fi
  local github_output_path="$case_dir/outputs.txt"
  local github_summary_path="$case_dir/summary.md"
  mkdir -p "$case_dir"
  printf '%s' "$summary_initial" > "$case_dir/summary.md"
  printf '%s' "$output_initial" > "$case_dir/outputs.txt"
  cp "$case_dir/summary.md" "$case_dir/expected-existing-summary.md"
  cp "$case_dir/outputs.txt" "$case_dir/expected-existing-outputs.txt"
  if [[ "$output_mode" == "directory" ]]; then
    github_output_path="$case_dir/output-target"
    mkdir -p "$github_output_path"
  fi
  if [[ "$summary_mode" == "directory" ]]; then
    github_summary_path="$case_dir/summary-target"
    mkdir -p "$github_summary_path"
  fi
  printf '{"schema_version":1,"chain_id":"11155111","contract_address":"previous","transaction_hash":"previous","run_id":"old","commit_sha":"old"}\n' \
    > "$case_dir/deployment-record.json"
  cp "$case_dir/deployment-record.json" "$case_dir/expected-existing-record.json"

  if SEPOLIA_RPC_URL="$EXPECTED_SEPOLIA_RPC_URL" \
    SEPOLIA_TEST_WALLET_PRIVATE_KEY="$signing_key" \
    GITHUB_STEP_SUMMARY="$github_summary_path" \
    GITHUB_OUTPUT="$github_output_path" \
    GITHUB_RUN_ID=4242 \
    GITHUB_SHA=abcdef0123456789abcdef0123456789abcdef01 \
    SEPOLIA_DEPLOYMENT_RECORD="$case_dir/deployment-record.json" \
    SEPOLIA_PENDING_DEPLOYMENT_FILE="$pending_file" \
    TEST_CALL_LOG="$case_dir/calls.log" \
    TEST_PROCESS_ARGS_LOG="$case_dir/process-args.log" \
    TEST_KEYSTORE_IMPORT_STDIN_OK="$case_dir/keystore-import-stdin-ok" \
    TEST_FORGE_CREATE_ARGS_LOG="$case_dir/forge-create-args.log" \
    TEST_PRIVATE_KEY="$TEST_PRIVATE_KEY" \
    TEST_KEYSTORE_IMPORT_STATUS="$keystore_import_status" \
    TEST_CHAIN_ID="$chain_id" \
    TEST_CHAIN_ID_STATUS="$chain_id_status" \
    TEST_POST_DEPLOY_CHAIN_ID="$post_deploy_chain_id" \
    TEST_POST_DEPLOY_CHAIN_ID_STATUS="$post_deploy_chain_id_status" \
    TEST_SIGNER="$signer" \
    TEST_FORGE_TEST_STATUS="$forge_test_status" \
    TEST_RECEIPT_RESULT="$receipt_result" \
    TEST_RECEIPT_DELAYED_LOOKUPS="${TEST_RECEIPT_DELAYED_LOOKUPS:-0}" \
    TEST_RECEIPT_STATUS="$receipt_status" \
    TEST_RECEIPT_STATUS_MODE="$receipt_status_mode" \
    TEST_RECEIPT_ADDRESS="$receipt_address" \
    TEST_RECEIPT_TRANSACTION_HASH="$receipt_transaction_hash" \
    TEST_DEPLOYED_ADDRESS="$deployed_address" \
    TEST_TRANSACTION_HASH="$transaction_hash" \
    TEST_EXTRA_DEPLOYED_ADDRESS="$extra_deployed_address" \
    TEST_EXTRA_TRANSACTION_HASH="$extra_transaction_hash" \
    TEST_RUNTIME_CODE="$runtime_code" \
    TEST_RUNTIME_HASH_STATUS="${TEST_RUNTIME_HASH_STATUS:-0}" \
    TEST_RUNTIME_HASH_OUTPUT="$case_dir/runtime-code-hash.txt" \
    TEST_RUNTIME_HASH_OUTPUT_OVERRIDE="${TEST_RUNTIME_HASH_OUTPUT_OVERRIDE:-}" \
    TEST_REAL_CAST="$(command -v cast)" \
    TEST_EXPECTED_RUNTIME_CODE="$EXPECTED_DEPLOYED_BYTECODE" \
    TEST_IMMUTABLE_POOL="$immutable_pool" \
    TEST_IMMUTABLE_SWAP_ROUTER="$immutable_swap_router" \
    TEST_IMMUTABLE_POOL_STATUS="${TEST_IMMUTABLE_POOL_STATUS:-0}" \
    TEST_IMMUTABLE_POOL_RESPONSE="${TEST_IMMUTABLE_POOL_RESPONSE:-$immutable_pool}" \
    TEST_IMMUTABLE_SWAP_ROUTER_STATUS="${TEST_IMMUTABLE_SWAP_ROUTER_STATUS:-0}" \
    TEST_IMMUTABLE_SWAP_ROUTER_RESPONSE="${TEST_IMMUTABLE_SWAP_ROUTER_RESPONSE:-$immutable_swap_router}" \
    TEST_FORGE_CREATE_STATUS="$forge_create_status" \
    TEST_RUNTIME_CODE_STATUS="$runtime_code_status" \
    TEST_OMIT_DEPLOYED_ADDRESS="$omit_deployed_address" \
    TEST_OMIT_TRANSACTION_HASH="$omit_transaction_hash" \
    TEST_WALLET_ADDRESS_STATUS="$wallet_address_status" \
    TEST_WALLET_ADDRESS_STDOUT_ERROR_MODE="$wallet_address_stdout_error_mode" \
    TEST_WALLET_ADDRESS_STDOUT_ERROR_MARKER="$case_dir/wallet-address-stdout-error-emitted" \
    TEST_FAIL_GITHUB_WRITE_STAGE="${TEST_PUBLICATION_FAIL_WRITE_STAGE:-}" \
    TEST_CANCEL_GITHUB_WRITE_STAGE="${TEST_PUBLICATION_CANCEL_WRITE_STAGE:-}" \
    TEST_GITHUB_SIGNAL_SENT="$case_dir/signal-sent" \
    TEST_REAL_CAT="$(command -v cat)" \
    TEST_FAIL_RECORD_SAVE="${TEST_PUBLICATION_FAIL_RECORD_SAVE:-}" \
    TEST_REAL_MV="$(command -v mv)" \
    TEST_REAL_TIMEOUT="$(command -v timeout)" \
    PATH="$STUB_BIN:$PATH" \
    "${deploy_command[@]}" > "$case_dir/stdout.log" 2> "$case_dir/stderr.log"; then
    LAST_EXIT_STATUS=0
  else
    LAST_EXIT_STATUS=$?
  fi

  LAST_CASE_DIR="$case_dir"
  LAST_RUNTIME_CODE_HASH=""
  if [[ -f "$case_dir/runtime-code-hash.txt" ]]; then
    LAST_RUNTIME_CODE_HASH="$(cat "$case_dir/runtime-code-hash.txt")"
  fi
  cat "$case_dir/stdout.log" "$case_dir/stderr.log" > "$case_dir/output.log"
  if [[ "$chain_id" == "11155111" && "$chain_id_status" -eq 0 &&
    "$keystore_import_status" -eq 0 &&
    "${TEST_RESUME_WITHOUT_SIGNER:-0}" != "1" ]] &&
    [[ ! -e "$case_dir/keystore-import-stdin-ok" ]]; then
    echo "FAIL: the signing key and generated password were not read from stdin by the keystore import" >&2
    cat "$case_dir/output.log" >&2
    exit 1
  fi
  for sensitive_file in \
    "$case_dir/stdout.log" \
    "$case_dir/stderr.log" \
    "$case_dir/output.log" \
    "$case_dir/process-args.log" \
    "$case_dir/calls.log" \
    "$case_dir/forge-create-args.log" \
    "$case_dir/outputs.txt" \
    "$case_dir/summary.md" \
    "$case_dir/deployment-record.json"; do
    if [[ -f "$sensitive_file" ]] && grep -Fq "$TEST_PRIVATE_KEY" "$sensitive_file"; then
      echo "FAIL: the signing key was exposed in output, process arguments, or a workflow file during $name" >&2
      echo "File: $sensitive_file" >&2
      exit 1
    fi
  done
  if [[ "$LAST_EXIT_STATUS" -eq 0 && -e "$pending_file" ]]; then
    echo "FAIL: a successful deployment left stale pending transaction state: $name" >&2
    cat "$pending_file" >&2
    exit 1
  fi
  if [[ "$LAST_EXIT_STATUS" -ne 0 ]] &&
    ! cmp -s "$case_dir/expected-existing-outputs.txt" "$case_dir/outputs.txt"; then
    echo "FAIL: workflow outputs changed during a failed deployment: $name" >&2
    cat "$case_dir/outputs.txt" >&2
    exit 1
  fi
  if [[ "$LAST_EXIT_STATUS" -ne 0 ]] &&
    ! cmp -s "$case_dir/expected-existing-summary.md" "$case_dir/summary.md"; then
    echo "FAIL: the step summary changed during a failed deployment: $name" >&2
    cat "$case_dir/summary.md" >&2
    exit 1
  fi
  if [[ "$LAST_EXIT_STATUS" -ne 0 ]] &&
    ! cmp -s "$case_dir/expected-existing-record.json" "$case_dir/deployment-record.json"; then
    echo "FAIL: a failed deployment verification replaced the previous record: $name" >&2
    cat "$case_dir/deployment-record.json" >&2
    exit 1
  fi
}

run_missing_configuration_case() {
  local name="$1"
  local missing_setting="$2"
  local expected_error="$3"
  local rejection_description="$missing_setting"
  local case_dir="$TEMP_DIR/$name"
  local github_output_path="$case_dir/outputs.txt"
  local github_summary_path="$case_dir/summary.md"
  local -a launch_env=()
  mkdir -p "$case_dir"
  printf 'existing workflow output\n' > "$github_output_path"
  printf 'existing workflow summary\n' > "$github_summary_path"
  printf '{"schema_version":1,"chain_id":"11155111","contract_address":"previous","transaction_hash":"previous"}\n' \
    > "$case_dir/deployment-record.json"
  cp "$github_output_path" "$case_dir/expected-existing-outputs.txt"
  cp "$github_summary_path" "$case_dir/expected-existing-summary.md"
  cp "$case_dir/deployment-record.json" "$case_dir/expected-existing-record.json"

  if [[ "$missing_setting" == "SEPOLIA_RPC_URL" ]]; then
    launch_env=(
      -u SEPOLIA_RPC_URL
      SEPOLIA_TEST_WALLET_PRIVATE_KEY="$TEST_PRIVATE_KEY"
    )
  elif [[ "$missing_setting" == "SEPOLIA_RPC_URL_WHITESPACE" ]]; then
    launch_env=(
      SEPOLIA_RPC_URL="   "
      SEPOLIA_TEST_WALLET_PRIVATE_KEY="$TEST_PRIVATE_KEY"
    )
    rejection_description="whitespace-only SEPOLIA_RPC_URL"
  else
    launch_env=(
      -u SEPOLIA_TEST_WALLET_PRIVATE_KEY
      SEPOLIA_RPC_URL="$EXPECTED_SEPOLIA_RPC_URL"
    )
  fi

  if env "${launch_env[@]}" \
    GITHUB_STEP_SUMMARY="$github_summary_path" \
    GITHUB_OUTPUT="$github_output_path" \
    SEPOLIA_DEPLOYMENT_RECORD="$case_dir/deployment-record.json" \
    TEST_CALL_LOG="$case_dir/calls.log" \
    PATH="$STUB_BIN:$PATH" \
    "$DEPLOY_SCRIPT" > "$case_dir/stdout.log" 2> "$case_dir/stderr.log"; then
    LAST_EXIT_STATUS=0
  else
    LAST_EXIT_STATUS=$?
  fi

  LAST_CASE_DIR="$case_dir"
  cat "$case_dir/stdout.log" "$case_dir/stderr.log" > "$case_dir/output.log"
  if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
    ! grep -Fq "$expected_error" "$case_dir/stderr.log"; then
    echo "FAIL: $rejection_description did not stop deployment with a clear error" >&2
    cat "$case_dir/output.log" >&2
    exit 1
  fi
  if [[ -s "$case_dir/stdout.log" ]] ||
    grep -Eq 'Preflight passed|Deployment confirmed on Sepolia|Deployment results were published' \
      "$case_dir/output.log"; then
    echo "FAIL: success output was produced with $rejection_description" >&2
    cat "$case_dir/output.log" >&2
    exit 1
  fi
  if [[ -s "$case_dir/calls.log" ]]; then
    echo "FAIL: cast or forge ran with $rejection_description" >&2
    cat "$case_dir/calls.log" >&2
    exit 1
  fi
  if ! cmp -s "$case_dir/expected-existing-outputs.txt" "$github_output_path" ||
    ! cmp -s "$case_dir/expected-existing-summary.md" "$github_summary_path" ||
    ! cmp -s "$case_dir/expected-existing-record.json" "$case_dir/deployment-record.json"; then
    echo "FAIL: workflow outputs, summary, or deployment record changed with $rejection_description" >&2
    exit 1
  fi
  echo "PASS: $rejection_description stops before cast or forge and preserves published files"
}

assert_no_create() {
  if grep -Fq 'forge create' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: forge create ran during $1" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi
}

assert_no_summary() {
  if [[ -s "$LAST_CASE_DIR/summary.md" ]]; then
    echo "FAIL: a deployment summary was written during $1" >&2
    cat "$LAST_CASE_DIR/summary.md" >&2
    exit 1
  fi
}

assert_invalid_wallet_address_rejected() {
  local address_description="$1"

  if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
    ! grep -Fq 'Refusing deployment: signer is not the designated Sepolia test wallet.' "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: the $address_description wallet address was not refused" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  if [[ "$(grep -c '^cast ' "$LAST_CASE_DIR/calls.log")" -ne 3 ]] ||
    [[ "$(grep -c '^cast chain-id ' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
    [[ "$(grep -c '^cast wallet import ' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
    [[ "$(grep -c '^cast wallet address ' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
    grep -q '^forge ' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: deployment checks continued after the $address_description wallet address" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi

  if grep -Fq 'Preflight passed.' "$LAST_CASE_DIR/output.log" ||
    grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: deployment success was reported after the $address_description wallet address" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  assert_no_summary "the $address_description wallet address"
}

assert_incomplete_forge_output_rejected() {
  local omitted_field="$1"
  local expected_error

  if [[ "$omitted_field" == "contract address" ]]; then
    expected_error='Deployment failed verification: forge create did not report a contract address.'
  else
    expected_error='Deployment failed verification: forge create did not report a transaction hash.'
  fi

  if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
    ! grep -Fq "$expected_error" "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: missing Forge $omitted_field was not rejected with the verification error" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  if ! grep -Fq 'forge create' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: forge create did not run for missing Forge $omitted_field" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi
  if [[ "$(grep -c '^cast chain-id' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
    grep -Eq '^cast (receipt|code) ' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: post-deployment RPC checks ran after Forge omitted $omitted_field" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi
  if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: a success message was printed after Forge omitted $omitted_field" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  assert_no_summary "Forge output missing $omitted_field"
}

assert_invalid_forge_metadata_rejected() {
  local field="$1"
  local expected_error="$2"
  local post_create_rpc_calls

  if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
    ! grep -Fq "$expected_error" "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: malformed Forge $field was not rejected with the verification error" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  if ! grep -Fq 'forge create' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: forge create did not run for malformed Forge $field" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi
  post_create_rpc_calls="$(
    awk '
      /^forge create/ {
        create_line = NR
        created = 1
      }
      created && /^cast / && NR > create_line { print }
    ' "$LAST_CASE_DIR/calls.log"
  )"
  if [[ -n "$post_create_rpc_calls" ]]; then
    echo "FAIL: post-deployment RPC checks ran after Forge reported malformed $field" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi
  if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: a success message was printed after Forge reported malformed $field" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  assert_no_summary "malformed Forge $field"
}

assert_receipt_status_rejected() {
  local expected_status="$1"

  if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
    ! grep -Fq "transaction receipt status was '$expected_status'" "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: a deployment receipt with $expected_status status was accepted" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  if ! grep -q '^cast receipt ' "$LAST_CASE_DIR/calls.log" ||
    grep -q '^cast code ' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: runtime code was checked after rejecting a receipt with $expected_status status" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi
  if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: a success message was printed after rejecting a receipt with $expected_status status" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  assert_no_summary "a receipt with $expected_status status"
}

assert_immutable_getter_rejected() {
  local getter="$1"
  local expected_error="$2"
  local expected_call_count="$3"

  if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
    ! grep -Fq "$expected_error" "$LAST_CASE_DIR/output.log" ||
    grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: the $getter immutable getter failure was accepted or reported deployment success" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  if [[ "$(grep -c '^cast call ' "$LAST_CASE_DIR/calls.log")" -ne "$expected_call_count" ]] ||
    ! grep -Fqx "cast call $EXPECTED_DEPLOYED_ADDRESS $getter()(address) --rpc-url $EXPECTED_SEPOLIA_RPC_URL" \
      "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: the $getter immutable getter response was not checked before stopping" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi

  for file_pair in \
    "$LAST_CASE_DIR/expected-existing-outputs.txt:$LAST_CASE_DIR/outputs.txt" \
    "$LAST_CASE_DIR/expected-existing-summary.md:$LAST_CASE_DIR/summary.md" \
    "$LAST_CASE_DIR/expected-existing-record.json:$LAST_CASE_DIR/deployment-record.json"; do
    local expected_file="${file_pair%%:*}"
    local actual_file="${file_pair#*:}"
    if ! cmp -s "$expected_file" "$actual_file"; then
      echo "FAIL: the $getter immutable getter failure changed prior publication data" >&2
      diff -u "$expected_file" "$actual_file" >&2 || true
      exit 1
    fi
  done
}

assert_verified_summary() {
  local summary_file="$LAST_CASE_DIR/summary.md"

  for expected in \
    '## Sepolia deployment verified' \
    '**Chain ID:** `11155111`' \
    "**Contract address:** \`$EXPECTED_DEPLOYED_ADDRESS\`" \
    "**Transaction:** [\`$EXPECTED_TRANSACTION_HASH\`](https://sepolia.etherscan.io/tx/$EXPECTED_TRANSACTION_HASH)" \
    "**Runtime code Keccak-256:** \`$LAST_RUNTIME_CODE_HASH\`"; do
    if ! grep -Fq -- "$expected" "$summary_file"; then
      echo "FAIL: the verified deployment summary is missing: $expected" >&2
      cat "$summary_file" >&2
      exit 1
    fi
  done

  if grep -Fq "$TEST_PRIVATE_KEY" "$summary_file"; then
    echo "FAIL: the signing key was written to the deployment summary" >&2
    exit 1
  fi
}

assert_verified_outputs() {
  local expected_outputs="$LAST_CASE_DIR/expected-outputs.txt"

  if [[ "$(grep -c '^cast keccak <runtime-code>$' "$LAST_CASE_DIR/calls.log")" -ne 1 ]]; then
    echo "FAIL: the confirmed runtime code was not hashed exactly once" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi

  printf 'chain_id=11155111\ncontract_address=%s\ntransaction_hash=%s\nruntime_code_hash=%s\n' \
    "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" \
    "$LAST_RUNTIME_CODE_HASH" > "$expected_outputs"
  if ! diff -u "$expected_outputs" "$LAST_CASE_DIR/outputs.txt"; then
    echo "FAIL: workflow outputs did not contain the verified Sepolia deployment details" >&2
    exit 1
  fi

  if grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/outputs.txt"; then
    echo "FAIL: the signing key was written to workflow outputs" >&2
    exit 1
  fi
}

assert_verified_record() {
  local record="$LAST_CASE_DIR/deployment-record.json"

  if ! jq -e \
    --arg address "$EXPECTED_DEPLOYED_ADDRESS" \
    --arg transaction "$EXPECTED_TRANSACTION_HASH" \
    --arg runtime_hash "$LAST_RUNTIME_CODE_HASH" \
    --arg run_id "4242" \
    --arg commit_sha "abcdef0123456789abcdef0123456789abcdef01" \
    '.schema_version == 1 and
     .chain_id == "11155111" and
     .contract_address == $address and
     .transaction_hash == $transaction and
     .runtime_code_hash == $runtime_hash and
     .run_id == $run_id and
     .commit_sha == $commit_sha and
     (.verified_at | type == "string" and test("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z$"))' \
    "$record" > /dev/null; then
    echo "FAIL: the machine-readable deployment record is missing expected verified details" >&2
    cat "$record" >&2
    exit 1
  fi

  if grep -Fq "$TEST_PRIVATE_KEY" "$record"; then
    echo "FAIL: the signing key was written to the deployment record" >&2
    exit 1
  fi
}

assert_repeated_forge_metadata_verified() {
  local description="$1"

  if [[ "$LAST_EXIT_STATUS" -ne 0 ]] ||
    ! grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: repeated equivalent Forge $description were not verified" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  if [[ "$(grep -c '^cast receipt ' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
    [[ "$(grep -c '^cast code ' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
    ! grep -Fqx "cast receipt $EXPECTED_TRANSACTION_HASH --rpc-url $EXPECTED_SEPOLIA_RPC_URL --confirmations 1 --json" \
      "$LAST_CASE_DIR/calls.log" ||
    ! grep -Fqx "cast code $EXPECTED_DEPLOYED_ADDRESS --rpc-url $EXPECTED_SEPOLIA_RPC_URL" \
      "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: receipt and runtime-code verification did not run for repeated equivalent Forge $description" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi

  assert_verified_outputs
  assert_verified_summary
  assert_verified_record
}

assert_ordered_calls() {
  local previous_line=0
  local needle
  local line

  for needle in "$@"; do
    line="$(awk -v needle="$needle" -v previous="$previous_line" 'NR > previous && index($0, needle) { print NR; exit }' "$LAST_CASE_DIR/calls.log")"
    if [[ -z "$line" || "$line" -le "$previous_line" ]]; then
      echo "FAIL: expected calls in order, missing or misplaced: $needle" >&2
      cat "$LAST_CASE_DIR/calls.log" >&2
      exit 1
    fi
    previous_line="$line"
  done
}

assert_forge_create_args() {
  local actual_args=()
  mapfile -t actual_args < "$LAST_CASE_DIR/forge-create-args.log"

  if [[ "${#actual_args[@]}" -ne 13 ]] ||
    [[ "${actual_args[0]-}" != "--rpc-url" ]] ||
    [[ "${actual_args[1]-}" != "$EXPECTED_SEPOLIA_RPC_URL" ]] ||
    [[ "${actual_args[2]-}" != "--keystore" ]] ||
    [[ "${actual_args[3]-}" != */keystores/sepolia-test-wallet ]] ||
    [[ "${actual_args[4]-}" != "--password-file" ]] ||
    [[ "${actual_args[5]-}" != */keystore-password ]] ||
    [[ "${actual_args[6]-}" != "--broadcast" ]] ||
    [[ "${actual_args[7]-}" != "--color" ]] ||
    [[ "${actual_args[8]-}" != "never" ]] ||
    [[ "${actual_args[9]-}" != "--constructor-args" ]] ||
    [[ "${actual_args[10]-}" != "$EXPECTED_POOL" ]] ||
    [[ "${actual_args[11]-}" != "$EXPECTED_SWAP_ROUTER_02" ]] ||
    [[ "${actual_args[12]-}" != "AaveV3LeverageFlashLoan.sol:AaveV3LeverageFlashLoan" ]] ||
    grep -Fxq -- "--private-key" "$LAST_CASE_DIR/forge-create-args.log"; then
    echo "FAIL: forge create did not target the expected Sepolia contract and constructor addresses" >&2
    cat "$LAST_CASE_DIR/forge-create-args.log" >&2
    exit 1
  fi
}

run_missing_configuration_case missing-rpc-url SEPOLIA_RPC_URL \
  'Set SEPOLIA_RPC_URL to a Sepolia JSON-RPC endpoint'
run_missing_configuration_case whitespace-only-rpc-url SEPOLIA_RPC_URL_WHITESPACE \
  'Refusing deployment: SEPOLIA_RPC_URL must not contain only whitespace.'
run_missing_configuration_case missing-wallet-key SEPOLIA_TEST_WALLET_PRIVATE_KEY \
  'Set the Replit secret for the Sepolia test wallet'

run_deploy_case wrong-chain 1 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]]; then
  echo "FAIL: a non-Sepolia chain was accepted" >&2
  exit 1
fi
if ! grep -Fq 'Refusing deployment: RPC chain ID is 1' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: the wrong-chain refusal was not reported" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq 'cast wallet address' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: signer lookup ran after the chain check failed" >&2
  exit 1
fi
assert_no_create "wrong-chain check"
echo "PASS: wrong-chain check stops before signer lookup and forge create"

assert_initial_chain_id_output_rejected() {
  local description="$1"
  local chain_id="$2"

  if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
    ! grep -Fq \
      "Refusing deployment: RPC chain ID is $chain_id, expected Sepolia (11155111)." \
      "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: the $description initial chain-ID response was not refused" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  if [[ "$(grep -c '^cast chain-id ' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
    grep -Eq '^(cast wallet|forge) ' "$LAST_CASE_DIR/calls.log" ||
    grep -Fq 'Preflight passed.' "$LAST_CASE_DIR/output.log" ||
    grep -Fq 'forge create' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: signer lookup or Forge ran after the $description chain-ID response" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi

  if [[ -s "$LAST_CASE_DIR/stdout.log" ]] ||
    grep -Eq 'Deployment confirmed on Sepolia|Deployment results were published' \
      "$LAST_CASE_DIR/output.log"; then
    echo "FAIL: successful deployment output was produced for the $description chain-ID response" >&2
    cat "$LAST_CASE_DIR/output.log" >&2
    exit 1
  fi

  assert_no_create "the $description initial chain-ID response"
  assert_no_summary "the $description initial chain-ID response"
  echo "PASS: the $description initial chain-ID response stops before signer lookup and Forge"
}

run_deploy_case empty-chain-id "" "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0
assert_initial_chain_id_output_rejected "empty" ""

MALFORMED_INITIAL_CHAIN_ID="not-a-chain-id"
run_deploy_case malformed-chain-id "$MALFORMED_INITIAL_CHAIN_ID" "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0
assert_initial_chain_id_output_rejected "malformed" "$MALFORMED_INITIAL_CHAIN_ID"

SIMULATED_CHAIN_ID_FAILURE_STATUS=41
run_deploy_case failed-chain-id-request 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 \
  "$SIMULATED_CHAIN_ID_FAILURE_STATUS"
if [[ "$LAST_EXIT_STATUS" -ne "$SIMULATED_CHAIN_ID_FAILURE_STATUS" ]] ||
  ! grep -Fq 'simulated chain-id RPC failure' "$LAST_CASE_DIR/output.log" ||
  ! grep -Fq "Refusing deployment: could not read the initial RPC chain ID (lookup exited with status $SIMULATED_CHAIN_ID_FAILURE_STATUS)." "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed initial chain-ID request did not preserve its status" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if [[ "$(grep -c '^cast chain-id' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
  grep -Eq '^(cast wallet|forge) ' "$LAST_CASE_DIR/calls.log" ||
  grep -Fq 'Preflight passed.' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'forge create' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: signer lookup or Forge ran after the initial chain-ID request failed" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
echo "PASS: a failed initial chain-ID request stops before signer lookup and Forge"

run_deploy_case wrong-signer 11155111 "0x0000000000000000000000000000000000000001" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]]; then
  echo "FAIL: an undesignated signer was accepted" >&2
  exit 1
fi
if ! grep -Fq 'Refusing deployment: signer is not the designated Sepolia test wallet.' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: the wrong-signer refusal was not reported" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq 'forge test' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: preflight ran after the signer check failed" >&2
  exit 1
fi
assert_no_create "wrong-signer check"
echo "PASS: wrong-signer check stops before preflight and forge create"

KEYSTORE_IMPORT_FAILURE_STATUS=44
TEST_KEYSTORE_IMPORT_STATUS="$KEYSTORE_IMPORT_FAILURE_STATUS" \
  run_deploy_case failed-keystore-import 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -ne "$KEYSTORE_IMPORT_FAILURE_STATUS" ]] ||
  ! grep -Fq 'Refusing deployment: could not prepare the temporary signing keystore.' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed temporary-keystore import was not refused with its status" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq 'cast wallet address' "$LAST_CASE_DIR/calls.log" ||
  grep -q '^forge ' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: signer lookup or Forge ran after the temporary-keystore import failed" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
assert_no_create "failed temporary-keystore import"
assert_no_summary "failed temporary-keystore import"
echo "PASS: a failed temporary-keystore import stops before signer lookup and preflight"

SIMULATED_WALLET_LOOKUP_FAILURE_STATUS=43
run_deploy_case failed-wallet-lookup 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0 valid \
  "$SIMULATED_WALLET_LOOKUP_FAILURE_STATUS"
if [[ "$LAST_EXIT_STATUS" -ne "$SIMULATED_WALLET_LOOKUP_FAILURE_STATUS" ]] ||
  ! grep -Fq "Refusing deployment: could not check the designated Sepolia test wallet (lookup exited with status $SIMULATED_WALLET_LOOKUP_FAILURE_STATUS)." "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed wallet-address lookup did not refuse deployment with its status" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/output.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/summary.md"; then
  echo "FAIL: the signing key was exposed in failed wallet lookup output or summary" >&2
  exit 1
fi
if ! grep -Fq 'cast wallet address' "$LAST_CASE_DIR/calls.log" ||
  grep -Fq 'forge test' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: wallet lookup failure did not stop before preflight" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
assert_no_create "failed wallet-address lookup"
if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: deployment success was reported after the wallet lookup failed" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a failed wallet-address lookup"
echo "PASS: a failed wallet-address lookup stops before preflight and forge create"

SIMULATED_WALLET_STDOUT_LOOKUP_FAILURE_STATUS=47
TEST_WALLET_ADDRESS_STDOUT_ERROR_MODE=stdout-only \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior workflow summary\n' \
  run_deploy_case failed-wallet-lookup-stdout-error 11155111 "$EXPECTED_SIGNER" 0 \
    success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0 valid \
    "$SIMULATED_WALLET_STDOUT_LOOKUP_FAILURE_STATUS"
if [[ ! -f "$LAST_CASE_DIR/wallet-address-stdout-error-emitted" ]] ||
  [[ "$LAST_EXIT_STATUS" -ne "$SIMULATED_WALLET_STDOUT_LOOKUP_FAILURE_STATUS" ]] ||
  ! grep -Fq "Refusing deployment: could not check the designated Sepolia test wallet (lookup exited with status $SIMULATED_WALLET_STDOUT_LOOKUP_FAILURE_STATUS)." "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a stdout-only wallet lookup error did not stay captured while preserving its failure status" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/stdout.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/stderr.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/output.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/summary.md"; then
  echo "FAIL: a stdout-only wallet lookup error exposed the signing key in workflow output or summary" >&2
  exit 1
fi
if ! cmp -s "$LAST_CASE_DIR/expected-existing-summary.md" "$LAST_CASE_DIR/summary.md" ||
  grep -Fq 'forge test' "$LAST_CASE_DIR/calls.log" ||
  grep -Fq 'Preflight passed.' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: the stdout-only wallet lookup failure changed the summary or continued into preflight" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_create "stdout-only failed wallet-address lookup"
echo "PASS: a stdout-only wallet lookup error stays out of workflow logs and summary and stops before preflight and forge create"

run_deploy_case empty-wallet-address 11155111 "" 0
assert_invalid_wallet_address_rejected "empty"
echo "PASS: an empty successful wallet-address response stops before preflight and forge create"

MALFORMED_WALLET_ADDRESS="not-an-ethereum-address"
run_deploy_case malformed-wallet-address 11155111 "$MALFORMED_WALLET_ADDRESS" 0
assert_invalid_wallet_address_rejected "malformed"
echo "PASS: a malformed successful wallet-address response stops before preflight and forge create"

run_deploy_case failed-preflight 11155111 "$EXPECTED_SIGNER" 23
if [[ "$LAST_EXIT_STATUS" -ne 23 ]] ||
  ! grep -Fq 'simulated forge test failure:' "$LAST_CASE_DIR/output.log" ||
  ! grep -Fq 'Preflight failed with status 23.' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed preflight was not reported with its status" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if ! grep -Fq 'forge test' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: the preflight test was not run" >&2
  exit 1
fi
if ! grep -Fq 'forge test did not inherit signing key' "$LAST_CASE_DIR/calls.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/output.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/summary.md"; then
  echo "FAIL: a failed preflight inherited or exposed the signing key" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  cat "$LAST_CASE_DIR/summary.md" >&2
  exit 1
fi
assert_no_create "failed preflight"
assert_no_summary "a failed preflight"
echo "PASS: failed preflight reports its status without inheriting the signing key or running forge create"

run_deploy_case successful-preflight 11155111 \
  "0xCC57E262D591D9D93CCAFFF1FC65D01A753DD82D" 0
if [[ "$LAST_EXIT_STATUS" -ne 0 ]]; then
  echo "FAIL: a valid guarded deployment did not complete" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_ordered_calls \
  'cast chain-id' \
  'cast wallet import' \
  'cast wallet address' \
  'forge test' \
  'forge create' \
  'cast chain-id' \
  'cast receipt' \
  'cast code' \
  'forge inspect' \
  'cast call' \
  'cast call'
assert_forge_create_args
assert_verified_summary
assert_verified_outputs
assert_verified_record
if ! grep -Fq "Deployment confirmed on Sepolia: $EXPECTED_DEPLOYED_ADDRESS" "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: successful deployment verification was not reported" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: the signing key was printed in deployment output" >&2
  exit 1
fi
echo "PASS: successful deployment requires the expected runtime code and constructor immutables"
echo "PASS: verified deployment metadata is recorded without signing keys"

run_deploy_case successful-numeric-receipt-status 11155111 "$EXPECTED_SIGNER" 0 \
  success 1
if [[ "$LAST_EXIT_STATUS" -ne 0 ]]; then
  echo "FAIL: a successful receipt with numeric status 1 did not complete" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_ordered_calls \
  'cast chain-id' \
  'cast wallet import' \
  'cast wallet address' \
  'forge test' \
  'forge create' \
  'cast chain-id' \
  'cast receipt' \
  'cast code' \
  'forge inspect' \
  'cast call' \
  'cast call'
assert_verified_summary
if ! grep -Fq "Deployment confirmed on Sepolia: $EXPECTED_DEPLOYED_ADDRESS" "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: numeric receipt status 1 did not produce a verified deployment" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: a numeric receipt status of 1 reaches runtime-code verification and produces a verified summary"

SIMULATED_CREATE_FAILURE_STATUS=37
run_deploy_case failed-create 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" \
  "$SIMULATED_CREATE_FAILURE_STATUS"
if [[ "$LAST_EXIT_STATUS" -ne "$SIMULATED_CREATE_FAILURE_STATUS" ]] ||
  ! grep -Fq "Deployment command failed with status $SIMULATED_CREATE_FAILURE_STATUS." "$LAST_CASE_DIR/output.log" ||
  ! grep -Fq 'simulated forge create failure: [REDACTED]' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed contract creation did not preserve and report its status" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/output.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/summary.md"; then
  echo "FAIL: the signing key was exposed in failed deployment output or summary" >&2
  exit 1
fi
POST_CREATE_RPC_CALLS="$(
  awk '
    /^forge create/ {
      create_line = NR
      created = 1
    }
    created && /^cast / && NR > create_line { print }
  ' "$LAST_CASE_DIR/calls.log"
)"
if [[ -n "$POST_CREATE_RPC_CALLS" ]]; then
  echo "FAIL: post-deployment RPC checks ran after forge create failed" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
assert_no_summary "a failed contract creation"
echo "PASS: failed contract creation reports its status and skips post-deployment RPC checks"

TEST_DEPLOY_TRACE=1 \
  run_deploy_case traced-failed-create 11155111 "$EXPECTED_SIGNER" 0 \
    success 0x1 "$EXPECTED_DEPLOYED_BYTECODE" 11155111 "$EXPECTED_DEPLOYED_ADDRESS" \
    "$SIMULATED_CREATE_FAILURE_STATUS"
if [[ "$LAST_EXIT_STATUS" -ne "$SIMULATED_CREATE_FAILURE_STATUS" ]] ||
  ! grep -Fq '+ set +x' "$LAST_CASE_DIR/stderr.log" ||
  ! grep -Fq "Deployment command failed with status $SIMULATED_CREATE_FAILURE_STATUS." "$LAST_CASE_DIR/output.log" ||
  ! grep -Fq 'simulated forge create failure: [REDACTED]' "$LAST_CASE_DIR/output.log" ||
  grep -Fq "$TEST_PRIVATE_KEY" "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: debug tracing exposed the signing key or changed failure reporting" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a traced failed contract creation"
echo "PASS: debug tracing is disabled before signing material is expanded and failure reporting remains safe"

run_deploy_case missing-deployed-address 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 1 0
assert_incomplete_forge_output_rejected "contract address"
echo "PASS: missing Forge contract address fails before post-deployment RPC checks"

run_deploy_case missing-transaction-hash 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 1
assert_incomplete_forge_output_rejected "transaction hash"
echo "PASS: missing Forge transaction hash fails before post-deployment RPC checks"

MALFORMED_DEPLOYED_ADDRESS="0x1234"
run_deploy_case malformed-forge-address 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 \
  0 valid 0 "$MALFORMED_DEPLOYED_ADDRESS"
assert_invalid_forge_metadata_rejected "contract address" \
  'Deployment failed verification: forge create did not report a valid contract address.'
echo "PASS: malformed Forge contract address fails before post-deployment RPC checks"

MALFORMED_TRANSACTION_HASH="not-a-transaction-hash"
run_deploy_case malformed-forge-transaction-hash 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 \
  0 valid 0 "$EXPECTED_DEPLOYED_ADDRESS" "$MALFORMED_TRANSACTION_HASH"
assert_invalid_forge_metadata_rejected "transaction hash" \
  'Deployment failed verification: forge create did not report a valid transaction hash.'
echo "PASS: malformed Forge transaction hash fails before post-deployment RPC checks"

CONFLICTING_DEPLOYED_ADDRESS="0xabcdef0123456789abcdef0123456789abcdef01"
run_deploy_case conflicting-forge-address 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 \
  0 valid 0 "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" 0 \
  "$EXPECTED_TRANSACTION_HASH" "$CONFLICTING_DEPLOYED_ADDRESS"
assert_invalid_forge_metadata_rejected "conflicting contract addresses" \
  'Deployment failed verification: forge create reported conflicting contract addresses.'
echo "PASS: conflicting Forge contract addresses fail before post-deployment RPC checks"

CONFLICTING_TRANSACTION_HASH="0xabcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
run_deploy_case conflicting-forge-transaction-hash 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 \
  0 valid 0 "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" 0 \
  "$EXPECTED_TRANSACTION_HASH" "" "$CONFLICTING_TRANSACTION_HASH"
assert_invalid_forge_metadata_rejected "conflicting transaction hashes" \
  'Deployment failed verification: forge create reported conflicting transaction hashes.'
echo "PASS: conflicting Forge transaction hashes fail before post-deployment RPC checks"

CASE_VARIANT_DEPLOYED_ADDRESS="0x$(tr '[:lower:]' '[:upper:]' <<< "${EXPECTED_DEPLOYED_ADDRESS:2}")"
run_deploy_case repeated-forge-address-case-variant 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 "$EXPECTED_DEPLOYED_BYTECODE" 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 \
  0 0 0 0 valid 0 "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" 0 \
  "$EXPECTED_TRANSACTION_HASH" "$CASE_VARIANT_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH"
assert_repeated_forge_metadata_verified "contract addresses with different hex letter case"
echo "PASS: a repeated case-insensitive Forge contract address reaches receipt and runtime-code verification"

CASE_VARIANT_TRANSACTION_HASH="0x$(tr '[:lower:]' '[:upper:]' <<< "${EXPECTED_TRANSACTION_HASH:2}")"
run_deploy_case repeated-forge-transaction-hash-case-variant 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 "$EXPECTED_DEPLOYED_BYTECODE" 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 \
  0 0 0 0 valid 0 "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" 0 \
  "$EXPECTED_TRANSACTION_HASH" "$EXPECTED_DEPLOYED_ADDRESS" "$CASE_VARIANT_TRANSACTION_HASH"
assert_repeated_forge_metadata_verified "transaction hashes with different hex letter case"
echo "PASS: a repeated case-insensitive Forge transaction hash reaches receipt and runtime-code verification"

run_deploy_case missing-receipt 11155111 "$EXPECTED_SIGNER" 0 missing
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'no confirmed receipt was available' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a missing deployment receipt was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if [[ "$(grep -c '^cast receipt ' "$LAST_CASE_DIR/calls.log")" -ne 4 ]] ||
  [[ "$(grep -c '^sleep 3$' "$LAST_CASE_DIR/calls.log")" -ne 3 ]] ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a missing receipt did not stop after the bounded retry period" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a missing receipt"
if grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: runtime code was checked without a receipt" >&2
  exit 1
fi
echo "PASS: a missing deployment receipt fails verification after bounded retries"

RESUME_PENDING_FILE="$TEMP_DIR/resume-pending-transaction"
TEST_PENDING_FILE_OVERRIDE="$RESUME_PENDING_FILE" \
  run_deploy_case interrupted-receipt-resume-initial 11155111 "$EXPECTED_SIGNER" 0 missing
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  [[ ! -f "$RESUME_PENDING_FILE" ]] ||
  [[ "$(cat "$RESUME_PENDING_FILE")" != "$EXPECTED_TRANSACTION_HASH" ]] ||
  [[ "$(stat -c '%a' "$RESUME_PENDING_FILE")" != "600" ]] ||
  [[ "$(grep -c '^forge create' "$LAST_CASE_DIR/calls.log")" -ne 1 ]]; then
  echo "FAIL: a broadcast transaction was not saved as private pending state after receipt retries expired" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
TEST_PENDING_FILE_OVERRIDE="$RESUME_PENDING_FILE" \
  TEST_RESUME_WITHOUT_SIGNER=1 \
  run_deploy_case interrupted-receipt-resumed 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -ne 0 ]] ||
  grep -Eq '^forge (test|create) ' "$LAST_CASE_DIR/calls.log" ||
  [[ "$(grep -c '^cast receipt ' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
  [[ -e "$RESUME_PENDING_FILE" ]] ||
  ! grep -Fq 'Resuming verification for pending Sepolia transaction' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: resuming a pending transaction launched another Forge test or deployment, or did not clear verified state" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_verified_record
echo "PASS: a new run resumes the saved transaction without another Forge deployment or signer"

TEST_RECEIPT_DELAYED_LOOKUPS=1 \
  run_deploy_case delayed-receipt 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -ne 0 ]] ||
  [[ "$(grep -c '^cast receipt ' "$LAST_CASE_DIR/calls.log")" -ne 2 ]] ||
  [[ "$(grep -c '^sleep 3$' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
  [[ "$(grep -c '^forge create' "$LAST_CASE_DIR/calls.log")" -ne 1 ]] ||
  ! grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a delayed receipt did not verify without starting another Forge deployment" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_verified_summary
echo "PASS: a delayed receipt is retried and verified without a second Forge deployment"

run_deploy_case malformed-receipt 11155111 "$EXPECTED_SIGNER" 0 malformed
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'transaction receipt was not a valid JSON object' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a malformed deployment receipt was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a malformed receipt"
if ! grep -q '^cast receipt ' "$LAST_CASE_DIR/calls.log" ||
  grep -q '^cast code ' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: runtime code was checked after receiving a malformed receipt" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
echo "PASS: a malformed deployment receipt fails before runtime code verification"

run_deploy_case failed-receipt 11155111 "$EXPECTED_SIGNER" 0 success 0x0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq "transaction receipt status was '0x0'" "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a reverted deployment transaction was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a failed receipt"
if grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: runtime code was checked for a reverted deployment" >&2
  exit 1
fi
echo "PASS: a failed deployment receipt fails verification"

run_deploy_case missing-receipt-status 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0 missing
assert_receipt_status_rejected "missing"
echo "PASS: a deployment receipt without a status fails before runtime code verification"

run_deploy_case malformed-receipt-status 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0 malformed
assert_receipt_status_rejected "pending"
echo "PASS: a deployment receipt with a malformed status fails before runtime code verification"

MISMATCHED_RECEIPT_ADDRESS="0xabcdef0123456789abcdef0123456789abcdef01"
run_deploy_case receipt-address-mismatch 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$MISMATCHED_RECEIPT_ADDRESS"
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'the receipt contract address did not match the deployed address' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a receipt naming a different contract was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a receipt naming a different contract"
if grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: runtime code was checked for a receipt naming a different contract" >&2
  exit 1
fi
echo "PASS: a mismatched receipt address fails before runtime code is checked"

MISMATCHED_RECEIPT_TRANSACTION_HASH="0xabcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
run_deploy_case receipt-transaction-hash-mismatch 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 \
  0 valid 0 "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" 0 \
  "$MISMATCHED_RECEIPT_TRANSACTION_HASH"
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'the receipt transaction hash did not match the transaction reported by Forge' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a successful receipt containing a different transaction hash was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if ! grep -q '^cast receipt ' "$LAST_CASE_DIR/calls.log" ||
  grep -q '^cast code ' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: runtime code was checked after rejecting a receipt with a different transaction hash" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: deployment success was reported after rejecting a receipt with a different transaction hash" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a receipt with a different transaction hash"
echo "PASS: a receipt with a different transaction hash fails before runtime code is checked"

run_deploy_case empty-receipt-address 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 ""
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'the receipt contract address did not match the deployed address' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a receipt with an empty contract address was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a receipt with an empty contract address"
if grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: runtime code was checked for a receipt with an empty contract address" >&2
  exit 1
fi
echo "PASS: an empty receipt address fails before runtime code is checked"

MALFORMED_RECEIPT_ADDRESS="not-an-address"
run_deploy_case malformed-receipt-address 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$MALFORMED_RECEIPT_ADDRESS"
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'the receipt contract address did not match the deployed address' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a receipt with a malformed contract address was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a receipt with a malformed contract address"
if grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: runtime code was checked for a receipt with a malformed contract address" >&2
  exit 1
fi
echo "PASS: a malformed receipt address fails before runtime code is checked"

run_deploy_case missing-runtime-code 11155111 "$EXPECTED_SIGNER" 0 success 0x1 0x
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'no runtime code exists' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a deployment address without runtime code was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "missing runtime code"
echo "PASS: missing runtime code fails verification"

run_deploy_case valid-even-runtime-code 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -ne 0 ]] ||
  ! grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: valid even-length runtime code was rejected" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_verified_outputs
assert_verified_summary
assert_verified_record
echo "PASS: valid even-length runtime code confirms the deployment"

TEST_RUNTIME_HASH_STATUS=9 \
  run_deploy_case failed-runtime-code-hash 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -ne 9 ]] ||
  ! grep -Fq 'could not hash the confirmed runtime code' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed runtime-code hash was accepted or reported unclearly" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a failed runtime-code hash"
echo "PASS: a failed runtime-code hash publishes no deployment results"

TEST_RUNTIME_HASH_OUTPUT_OVERRIDE=not-a-keccak-hash \
  run_deploy_case malformed-runtime-code-hash 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'the confirmed runtime code hash was invalid' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a malformed runtime-code hash was accepted or reported unclearly" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a malformed runtime-code hash"
echo "PASS: a malformed runtime-code hash publishes no deployment results"

MISMATCHED_RUNTIME_CODE="$(
  python3 - "$EXPECTED_DEPLOYED_BYTECODE" <<'PY'
import sys

code = bytearray.fromhex(sys.argv[1][2:])
code[0] ^= 1
print("0x" + code.hex())
PY
)"
run_deploy_case mismatched-runtime-code 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 "$MISMATCHED_RUNTIME_CODE"
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'runtime code did not match the expected Foundry build' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a different runtime bytecode was not rejected" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if grep -Fq 'cast call ' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: constructor immutables were queried after runtime bytecode failed verification" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
assert_no_summary "runtime bytecode mismatch"
echo "PASS: runtime bytecode that differs from the Foundry build publishes no deployment results"

MISMATCHED_IMMUTABLE_POOL="0x1111111111111111111111111111111111111111"
run_deploy_case mismatched-immutable-pool 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 "$EXPECTED_DEPLOYED_BYTECODE" 11155111 \
  "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0 valid 0 \
  "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" 0 \
  "$EXPECTED_TRANSACTION_HASH" "" "" "$MISMATCHED_IMMUTABLE_POOL"
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'Aave pool constructor value did not match' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a runtime with the wrong constructor immutable value was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "constructor immutable mismatch"
echo "PASS: constructor-specific immutable values are checked against deployment arguments"

SIMULATED_IMMUTABLE_GETTER_FAILURE_STATUS=42
TEST_IMMUTABLE_POOL_STATUS="$SIMULATED_IMMUTABLE_GETTER_FAILURE_STATUS" \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior GitHub output\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior deployment summary\n' \
  run_deploy_case failed-immutable-pool-getter 11155111 "$EXPECTED_SIGNER" 0
assert_immutable_getter_rejected aavePool \
  'could not read the Aave pool constructor value' 1
if ! grep -Fq 'simulated immutable pool RPC failure' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: the Aave pool getter RPC failure was not simulated" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: an Aave pool getter RPC failure preserves previous publication data"

TEST_IMMUTABLE_POOL_RESPONSE="not-an-address" \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior GitHub output\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior deployment summary\n' \
  run_deploy_case malformed-immutable-pool-getter 11155111 "$EXPECTED_SIGNER" 0
assert_immutable_getter_rejected aavePool \
  'the Aave pool constructor value was not a valid address' 1
echo "PASS: a malformed Aave pool getter response preserves previous publication data"

TEST_IMMUTABLE_SWAP_ROUTER_STATUS="$SIMULATED_IMMUTABLE_GETTER_FAILURE_STATUS" \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior GitHub output\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior deployment summary\n' \
  run_deploy_case failed-immutable-swap-router-getter 11155111 "$EXPECTED_SIGNER" 0
assert_immutable_getter_rejected swapRouter \
  'could not read the swap router constructor value' 2
if ! grep -Fq 'simulated immutable swap-router RPC failure' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: the swap-router getter RPC failure was not simulated" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: a swap-router getter RPC failure preserves previous publication data"

TEST_IMMUTABLE_SWAP_ROUTER_RESPONSE="0x1234" \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior GitHub output\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior deployment summary\n' \
  run_deploy_case malformed-immutable-swap-router-getter 11155111 "$EXPECTED_SIGNER" 0
assert_immutable_getter_rejected swapRouter \
  'the swap router constructor value was not a valid address' 2
echo "PASS: a malformed swap-router getter response preserves previous publication data"

run_deploy_case malformed-runtime-code 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0xnot-hex
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'no runtime code exists' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: malformed runtime code was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if ! grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: the malformed runtime-code response was not exercised" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: deployment success was reported after receiving malformed runtime code" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "malformed runtime code"
echo "PASS: malformed runtime code fails verification without workflow outputs or a success summary"

run_deploy_case odd-length-runtime-code 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0xabc
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'no runtime code exists' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: odd-length runtime code was accepted" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if ! grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: the odd-length runtime-code response was not exercised" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: deployment success was reported after receiving odd-length runtime code" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "odd-length runtime code"
echo "PASS: odd-length runtime code fails verification without workflow outputs or a success summary"

SIMULATED_RUNTIME_CODE_FAILURE_STATUS=42
run_deploy_case failed-runtime-code-request 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 \
  "$SIMULATED_RUNTIME_CODE_FAILURE_STATUS"
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'simulated runtime-code RPC failure' "$LAST_CASE_DIR/output.log" ||
  ! grep -Fq 'could not read runtime code' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed runtime-code request was accepted or not reported" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if ! grep -Fq 'cast code' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: the failed runtime-code request was not exercised" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
assert_no_summary "a failed runtime-code request"
echo "PASS: a failed runtime-code request fails verification without a success summary"

run_deploy_case wrong-post-deploy-chain 11155111 "$EXPECTED_SIGNER" 0 success 0x1 0x6000 1
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'expected Sepolia (11155111)' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: deployment verification accepted a non-Sepolia RPC" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a non-Sepolia post-deployment chain"
if grep -Fq 'cast receipt' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: receipt was checked after the RPC chain changed" >&2
  exit 1
fi
echo "PASS: the post-deploy chain ID must still be Sepolia"

SIMULATED_POST_DEPLOY_CHAIN_ID_FAILURE_STATUS=42
run_deploy_case failed-post-deploy-chain-id-request 11155111 "$EXPECTED_SIGNER" 0 \
  success 0x1 0x6000 11155111 "$EXPECTED_DEPLOYED_ADDRESS" 0 0 0 0 0 valid 0 \
  "$EXPECTED_DEPLOYED_ADDRESS" "$EXPECTED_TRANSACTION_HASH" \
  "$SIMULATED_POST_DEPLOY_CHAIN_ID_FAILURE_STATUS"
if [[ "$LAST_EXIT_STATUS" -ne "$SIMULATED_POST_DEPLOY_CHAIN_ID_FAILURE_STATUS" ]] ||
  ! grep -Fq 'simulated post-deployment chain-id RPC failure' "$LAST_CASE_DIR/output.log" ||
  ! grep -Fq 'could not read the RPC chain ID after deployment' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed post-deployment chain-ID request was accepted or its status was lost" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
if [[ "$(grep -c '^cast chain-id' "$LAST_CASE_DIR/calls.log")" -ne 2 ]] ||
  grep -Eq '^cast (receipt|code) ' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: receipt or runtime-code checks ran after the post-deployment chain-ID request failed" >&2
  cat "$LAST_CASE_DIR/calls.log" >&2
  exit 1
fi
if grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: deployment success was reported after the post-deployment chain-ID request failed" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_no_summary "a failed post-deployment chain-ID request"
echo "PASS: a failed post-deployment chain-ID request preserves its status and publishes no results"

TEST_PUBLICATION_OUTPUT_MODE=directory \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior output=kept\n' \
  run_deploy_case unavailable-github-output 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'GitHub step output path is not a regular file' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: an unavailable GitHub output path did not fail clearly before publication" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: an unavailable GitHub output path preserves all earlier publication data"

TEST_PUBLICATION_SUMMARY_MODE=directory \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior output=kept\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior summary kept\n' \
  run_deploy_case unavailable-github-summary 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'GitHub step summary path is not a regular file' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: an unavailable GitHub summary path did not fail clearly before publication" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: an unavailable GitHub summary path does not leave workflow outputs or a new record"

TEST_PUBLICATION_FAIL_WRITE_STAGE=output \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior output=kept\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior summary kept\n' \
  run_deploy_case failed-github-output-write 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'writing GitHub step outputs failed' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a partial GitHub output write was not reported as a failed publication" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: a partial GitHub output write is rolled back and keeps the previous record"

TEST_PUBLICATION_FAIL_WRITE_STAGE=summary \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior output=kept\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior summary kept\n' \
  run_deploy_case failed-github-summary-write 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'writing the GitHub step summary failed' "$LAST_CASE_DIR/output.log" ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a partial GitHub summary write was not reported as a failed publication" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: a partial GitHub summary write rolls back both GitHub files and keeps the previous record"

TEST_PUBLICATION_FAIL_RECORD_SAVE=1 \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior output=kept\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior summary kept\n' \
  run_deploy_case failed-deployment-record-save 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -eq 0 ]] ||
  ! grep -Fq 'saving the deployment record failed' "$LAST_CASE_DIR/output.log" ||
  [[ ! -f "$LAST_CASE_DIR/pending-transaction" ]] ||
  [[ "$(cat "$LAST_CASE_DIR/pending-transaction")" != "$EXPECTED_TRANSACTION_HASH" ]] ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: a failed deployment-record replacement was not reported or cleared pending recovery state" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: a failed deployment-record replacement rolls back GitHub outputs and keeps the previous record"

TEST_PUBLICATION_CANCEL_WRITE_STAGE=output \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior output=kept\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior summary kept\n' \
  run_deploy_case cancelled-github-output-write 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -ne 143 ]] ||
  [[ ! -e "$LAST_CASE_DIR/signal-sent" ]] ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: cancelling during the GitHub output write did not fail publication cleanly" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: SIGTERM during the GitHub output write restores prior files and keeps the previous record"

TEST_PUBLICATION_CANCEL_WRITE_STAGE=summary \
  TEST_PUBLICATION_OUTPUT_INITIAL=$'prior output=kept\n' \
  TEST_PUBLICATION_SUMMARY_INITIAL=$'prior summary kept\n' \
  run_deploy_case cancelled-github-summary-write 11155111 "$EXPECTED_SIGNER" 0
if [[ "$LAST_EXIT_STATUS" -ne 143 ]] ||
  [[ ! -e "$LAST_CASE_DIR/signal-sent" ]] ||
  grep -Fq 'Deployment confirmed on Sepolia:' "$LAST_CASE_DIR/output.log"; then
  echo "FAIL: cancelling during the GitHub summary write did not fail publication cleanly" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
echo "PASS: SIGTERM during the GitHub summary write restores both files and keeps the previous record"

echo "All Sepolia deployment guard tests passed."
