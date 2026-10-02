#!/usr/bin/env python3
"""Append one measured Sepolia DAI/LINK quote to the monitoring history."""

import argparse
import csv
import re
from datetime import datetime, timezone
from pathlib import Path

WEI_PER_TOKEN = 10**18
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


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--commit-sha", required=True)
    parser.add_argument("--check-status", required=True, choices=["passed", "failed"])
    args = parser.parse_args()

    metrics = read_metrics(args.log)
    if args.check_status == "passed" and any(
        value is None for value in metrics.values()
    ):
        raise ValueError("Successful Foundry check did not log all expected metrics")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    new_file = not args.output.exists() or args.output.stat().st_size == 0
    with args.output.open("a", encoding="utf-8", newline="") as history:
        writer = csv.DictWriter(history, fieldnames=FIELDS)
        if new_file:
            writer.writeheader()
        quote_wei = metrics["quote_link_wei"]
        writer.writerow(
            {
                "recorded_at_utc": datetime.now(timezone.utc).strftime(
                    "%Y-%m-%dT%H:%M:%SZ"
                ),
                "run_id": args.run_id,
                "commit_sha": args.commit_sha,
                "check_status": args.check_status,
                "block_number": (
                    metrics["block_number"]
                    if metrics["block_number"] is not None
                    else ""
                ),
                "quote_status": "measured" if quote_wei is not None else "unavailable",
                "quote_link_per_dai": (
                    link_per_dai(quote_wei) if quote_wei is not None else ""
                ),
                "quote_link_wei": quote_wei if quote_wei is not None else "",
                "active_liquidity_raw": (
                    metrics["active_liquidity_raw"]
                    if metrics["active_liquidity_raw"] is not None
                    else ""
                ),
            }
        )


if __name__ == "__main__":
    main()