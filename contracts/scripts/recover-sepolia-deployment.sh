#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" -ne 4 ]]; then
  echo "Usage: $0 <run-log> <current-run-id> <github-output> <deployment-record>" >&2
  exit 2
fi

RUN_LOG="$1"
CURRENT_RUN_ID="$2"
GITHUB_OUTPUT_PATH="$3"
RECORD_PATH="$4"
MARKER_PREFIX="SEPOLIA_VERIFIED_ARCHIVE_FAILURE="

if [[ ! -f "$RUN_LOG" ]]; then
  echo "Could not inspect the previous Sepolia run log." >&2
  exit 1
fi
if [[ ! "$CURRENT_RUN_ID" =~ ^[0-9]+$ ]]; then
  echo "Could not recover the Sepolia deployment: the current workflow run ID is invalid." >&2
  exit 1
fi
mapfile -t MATCHING_MARKERS < <(
  awk -F '\t' -v prefix="$MARKER_PREFIX" \
    'index($NF, prefix) == 1 { print substr($NF, length(prefix) + 1) }' \
    "$RUN_LOG"
)

if [[ "${#MATCHING_MARKERS[@]}" -eq 0 ]]; then
  # The caller treats this status as "not an archive-failure run".
  exit 4
fi
if [[ "${#MATCHING_MARKERS[@]}" -ne 1 ]]; then
  echo "Could not recover the Sepolia deployment: the previous run log contains ambiguous archive-failure records." >&2
  exit 1
fi

RECOVERY_RECORD="${MATCHING_MARKERS[0]}"
if ! jq -e '
  .schema_version == 1 and
  .chain_id == "11155111" and
  (.contract_address | type == "string" and test("^0x[[:xdigit:]]{40}$")) and
  (.transaction_hash | type == "string" and test("^0x[[:xdigit:]]{64}$")) and
  (.runtime_code_hash == null or
    (.runtime_code_hash | type == "string" and test("^0x[[:xdigit:]]{64}$"))) and
  (.run_id | type == "string" and test("^[0-9]+$")) and
  (.commit_sha == null or (.commit_sha | type == "string" and test("^[[:xdigit:]]{40,64}$"))) and
  (.verified_at | type == "string" and test("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z$"))
' <<< "$RECOVERY_RECORD" > /dev/null; then
  echo "Could not recover the Sepolia deployment: the archive-failure record is invalid." >&2
  exit 1
fi
if [[ -L "$GITHUB_OUTPUT_PATH" ]] || [[ ! -f "$GITHUB_OUTPUT_PATH" ]]; then
  echo "Could not recover the Sepolia deployment: the GitHub output path is not a regular file." >&2
  exit 1
fi

RECORD_DIR="$(dirname -- "$RECORD_PATH")"
if ! mkdir -p -- "$RECORD_DIR"; then
  echo "Could not recover the Sepolia deployment: the record directory could not be created." >&2
  exit 1
fi
if [[ -L "$RECORD_PATH" ]] ||
  { [[ -e "$RECORD_PATH" ]] && [[ ! -f "$RECORD_PATH" ]]; }; then
  echo "Could not recover the Sepolia deployment: the record path is not a regular file." >&2
  exit 1
fi

RECORD_TMP="$(mktemp "${RECORD_PATH}.tmp.XXXXXX")"
OUTPUT_TMP="$(mktemp "${GITHUB_OUTPUT_PATH}.tmp.XXXXXX")"
cleanup() {
  rm -f -- "$RECORD_TMP" "$OUTPUT_TMP"
}
trap cleanup EXIT

if ! jq -c --arg archive_run_id "$CURRENT_RUN_ID" \
  '. + {archive_run_id: $archive_run_id}' \
  <<< "$RECOVERY_RECORD" > "$RECORD_TMP"; then
  echo "Could not recover the Sepolia deployment: the replacement record could not be prepared." >&2
  exit 1
fi

{
  printf 'chain_id=%s\n' "$(jq -r '.chain_id' "$RECORD_TMP")"
  printf 'contract_address=%s\n' "$(jq -r '.contract_address' "$RECORD_TMP")"
  printf 'transaction_hash=%s\n' "$(jq -r '.transaction_hash' "$RECORD_TMP")"
  printf 'runtime_code_hash=%s\n' "$(jq -r '.runtime_code_hash // empty' "$RECORD_TMP")"
  printf 'run_id=%s\n' "$(jq -r '.run_id' "$RECORD_TMP")"
  printf 'commit_sha=%s\n' "$(jq -r '.commit_sha // empty' "$RECORD_TMP")"
  printf 'record_path=%s\n' "$RECORD_PATH"
  printf 'recovered=true\n'
} > "$OUTPUT_TMP"

if ! mv -- "$RECORD_TMP" "$RECORD_PATH"; then
  echo "Could not recover the Sepolia deployment: saving the replacement record failed." >&2
  exit 1
fi
if ! cat "$OUTPUT_TMP" >> "$GITHUB_OUTPUT_PATH"; then
  echo "Could not recover the Sepolia deployment: writing GitHub step outputs failed." >&2
  exit 1
fi

echo "Recovered verified Sepolia deployment metadata from the failed archive run."