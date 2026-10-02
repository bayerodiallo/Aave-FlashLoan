#!/usr/bin/env python3
"""Append one measured Sepolia DAI/LINK quote to the monitoring history."""

import argparse
import csv
import gzip
import re
from datetime import datetime, timezone
from pathlib import Path

WEI_PER_TOKEN = 10**18
RETAINED_MONTHS = 4
METRICS = {
    "block_number": "SEPOLIA_MONITOR_METRIC_BLOCK_NUMBER",
    "quote_link_wei": "SEPOLIA_MONITOR_METRIC_QUOTE_LINK_WEI",
    "active_liquidity_raw": "SEPOLIA_MONITOR_METRIC_ACTIVE_LIQUIDITY",
}
FIELDS = [
    "recorded_at_utc",
    "run_id",
    "commit_sha",
    "check_status",
    "block_number",
    "quote_status",
    "quote_link_per_dai",
    "quote_link_wei",
    "active_liquidity_raw",
]


def link_per_dai(quote_wei: int) -> str:
    whole, fractional = divmod(quote_wei, WEI_PER_TOKEN)
    return f"{whole}.{fractional:018d}"


def read_metrics(log_path: Path) -> dict[str, int | None]:
    log = log_path.read_text(encoding="utf-8")
    values: dict[str, int | None] = {}
    for field, marker in METRICS.items():
        matches = re.findall(rf"{re.escape(marker)}[^\d]*(\d+)", log)
        values[field] = int(matches[-1]) if matches else None
    return values


def read_history(path: Path) -> list[dict[str, str]]:
    if not path.exists() or path.stat().st_size == 0:
        return []

    with path.open(encoding="utf-8", newline="") as history:
        reader = csv.DictReader(history)
        if reader.fieldnames != FIELDS:
            raise ValueError(f"{path} does not have the expected CSV header")
        rows = list(reader)

    if any(
        None in row or any(row.get(field) is None for field in FIELDS)
        for row in rows
    ):
        raise ValueError(f"{path} contains a malformed CSV row")
    return rows


def row_month(row: dict[str, str]) -> tuple[int, str]:
    try:
        timestamp = datetime.strptime(row["recorded_at_utc"][:10], "%Y-%m-%d")
    except ValueError as error:
        raise ValueError(
            f"Invalid recorded_at_utc value in history: {row['recorded_at_utc']!r}"
        ) from error
    return timestamp.year * 12 + timestamp.month - 1, timestamp.strftime("%Y-%m")


def write_history(path: Path, rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary_path = path.with_name(f".{path.name}.tmp")
    with temporary_path.open("w", encoding="utf-8", newline="") as history:
        writer = csv.DictWriter(history, fieldnames=FIELDS)
        writer.writeheader()
        writer.writerows(rows)
    temporary_path.replace(path)


def write_month_archive(
    archive_dir: Path, month: str, rows: list[dict[str, str]]
) -> None:
    archive_dir.mkdir(parents=True, exist_ok=True)
    archive_path = archive_dir / f"sepolia-liquidity-archive-{month}.csv.gz"
    temporary_path = archive_path.with_name(f".{archive_path.name}.tmp")
    with gzip.open(temporary_path, "wt", encoding="utf-8", newline="") as archive:
        writer = csv.DictWriter(archive, fieldnames=FIELDS)
        writer.writeheader()
        writer.writerows(rows)
    temporary_path.replace(archive_path)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument(
        "--pending-output",
        required=True,
        type=Path,
        help="Write the untrimmed snapshot before publishing the trimmed history.",
    )
    parser.add_argument(
        "--archive-dir",
        required=True,
        type=Path,
        help="Directory for compressed archives of expired calendar months.",
    )
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--commit-sha", required=True)
    parser.add_argument("--check-status", required=True, choices=["passed", "failed"])
    args = parser.parse_args()

    metrics = read_metrics(args.log)
    if args.check_status == "passed" and any(
        value is None for value in metrics.values()
    ):
        raise ValueError("Successful Foundry check did not log all expected metrics")

    rows = read_history(args.output)
    if not any(row["run_id"] == args.run_id for row in rows):
        quote_wei = metrics["quote_link_wei"]
        rows.append(
            {
                "recorded_at_utc": datetime.now(timezone.utc).strftime(
                    "%Y-%m-%dT%H:%M:%SZ"
                ),
                "run_id": args.run_id,
                "commit_sha": args.commit_sha,
                "check_status": args.check_status,
                "block_number": (
                    str(metrics["block_number"])
                    if metrics["block_number"] is not None
                    else ""
                ),
                "quote_status": "measured" if quote_wei is not None else "unavailable",
                "quote_link_per_dai": (
                    link_per_dai(quote_wei) if quote_wei is not None else ""
                ),
                "quote_link_wei": str(quote_wei) if quote_wei is not None else "",
                "active_liquidity_raw": (
                    str(metrics["active_liquidity_raw"])
                    if metrics["active_liquidity_raw"] is not None
                    else ""
                ),
            }
        )

    now = datetime.now(timezone.utc)
    retention_start = now.year * 12 + now.month - RETAINED_MONTHS
    retained_rows: list[dict[str, str]] = []
    expired_by_month: dict[str, list[dict[str, str]]] = {}
    for row in rows:
        month_number, month_name = row_month(row)
        if month_number < retention_start:
            expired_by_month.setdefault(month_name, []).append(row)
        else:
            retained_rows.append(row)

    # Keep a complete candidate available for retries if archive publication fails.
    write_history(args.pending_output, rows)
    for month, expired_rows in sorted(expired_by_month.items()):
        write_month_archive(args.archive_dir, month, expired_rows)
    write_history(args.output, retained_rows)

if __name__ == "__main__":
    main()
