#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if ! command -v actionlint >/dev/null 2>&1; then
  echo "actionlint is required to validate GitHub Actions workflows." >&2
  echo "Install the pinned version with: go install github.com/rhysd/actionlint/cmd/actionlint@v1.7.7" >&2
  exit 1
fi

mapfile -d '' workflow_files < <(
  find .github/workflows -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z
)

if ((${#workflow_files[@]} == 0)); then
  echo "No GitHub Actions workflow files were found in .github/workflows." >&2
  exit 1
fi

actionlint -oneline "${workflow_files[@]}"