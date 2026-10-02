#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_SCRIPT="$SCRIPT_DIR/deploy-sepolia.sh"
TEMP_DIR="$(mktemp -d)"
STUB_BIN="$TEMP_DIR/bin"
mkdir -p "$STUB_BIN"
trap 'rm -rf "$TEMP_DIR"' EXIT

cat > "$STUB_BIN/cast" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

printf 'cast %s\n' "$*" >> "$TEST_CALL_LOG"
case "${1-}" in
  chain-id)
    printf '%s\n' "$TEST_CHAIN_ID"
    ;;
  wallet)
    if [[ "${2-}" != "address" ]]; then
      echo "Unexpected cast wallet command: $*" >&2
      exit 2
    fi
    printf '%s\n' "$TEST_SIGNER"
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
    exit "$TEST_FORGE_TEST_STATUS"
    ;;
  create)
    ;;
  *)
    echo "Unexpected forge command: $*" >&2
    exit 2
    ;;
esac
STUB

chmod +x "$STUB_BIN/cast" "$STUB_BIN/forge"

EXPECTED_SIGNER="0xcc57e262d591d9d93ccafff1fc65d01a753dd82d"
LAST_CASE_DIR=""
LAST_EXIT_STATUS=0

run_deploy_case() {
  local name="$1"
  local chain_id="$2"
  local signer="$3"
  local forge_test_status="$4"
  local case_dir="$TEMP_DIR/$name"
  mkdir -p "$case_dir"

  if SEPOLIA_RPC_URL="https://rpc.invalid" \
    SEPOLIA_TEST_WALLET_PRIVATE_KEY="not-a-real-private-key" \
    TEST_CALL_LOG="$case_dir/calls.log" \
    TEST_CHAIN_ID="$chain_id" \
    TEST_SIGNER="$signer" \
    TEST_FORGE_TEST_STATUS="$forge_test_status" \
    PATH="$STUB_BIN:$PATH" \
    "$DEPLOY_SCRIPT" > "$case_dir/output.log" 2>&1; then
    LAST_EXIT_STATUS=0
  else
    LAST_EXIT_STATUS=$?
  fi

  LAST_CASE_DIR="$case_dir"
}

assert_no_create() {
  if grep -Fq 'forge create' "$LAST_CASE_DIR/calls.log"; then
    echo "FAIL: forge create ran during $1" >&2
    cat "$LAST_CASE_DIR/calls.log" >&2
    exit 1
  fi
}

assert_ordered_calls() {
  local previous_line=0
  local needle
  local line

  for needle in "$@"; do
    line="$(awk -v needle="$needle" 'index($0, needle) { print NR; exit }' "$LAST_CASE_DIR/calls.log")"
    if [[ -z "$line" || "$line" -le "$previous_line" ]]; then
      echo "FAIL: expected calls in order, missing or misplaced: $needle" >&2
      cat "$LAST_CASE_DIR/calls.log" >&2
      exit 1
    fi
    previous_line="$line"
  done
}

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

run_deploy_case failed-preflight 11155111 "$EXPECTED_SIGNER" 23
if [[ "$LAST_EXIT_STATUS" -eq 0 ]]; then
  echo "FAIL: a failed preflight was accepted" >&2
  exit 1
fi
if ! grep -Fq 'forge test' "$LAST_CASE_DIR/calls.log"; then
  echo "FAIL: the preflight test was not run" >&2
  exit 1
fi
assert_no_create "failed preflight"
echo "PASS: failed preflight stops before forge create"

run_deploy_case successful-preflight 11155111 \
  "0xCC57E262D591D9D93CCAFFF1FC65D01A753DD82D" 0
if [[ "$LAST_EXIT_STATUS" -ne 0 ]]; then
  echo "FAIL: a valid guarded deployment did not complete" >&2
  cat "$LAST_CASE_DIR/output.log" >&2
  exit 1
fi
assert_ordered_calls \
  'cast chain-id' \
  'cast wallet address' \
  'forge test' \
  'forge create'
echo "PASS: forge create is reached only after chain, signer, and preflight checks"

echo "All Sepolia deployment guard tests passed."