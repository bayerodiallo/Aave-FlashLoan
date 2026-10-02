import csv
import gzip
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
RECORDER_PATH = REPOSITORY_ROOT / "scripts" / "record-sepolia-liquidity.py"


class SepoliaLiquidityRecorderTests(unittest.TestCase):
    def run_recorder(
        self, log_contents, check_status, *, initial_rows=None, run_id="run-123"
    ):
        temporary_directory = tempfile.TemporaryDirectory()
        self.addCleanup(temporary_directory.cleanup)
        directory = Path(temporary_directory.name)
        log_path = directory / "check.log"
        output_path = directory / "history.csv"
        pending_path = directory / "pending.csv"
        archive_dir = directory / "archives"
        log_path.write_text(log_contents, encoding="utf-8")
        if initial_rows is not None:
            with output_path.open("w", encoding="utf-8", newline="") as history:
                writer = csv.DictWriter(
                    history,
                    fieldnames=[
                        "recorded_at_utc",
                        "run_id",
                        "commit_sha",
                        "check_status",
                        "block_number",
                        "quote_status",
                        "quote_link_per_dai",
                        "quote_link_wei",
                        "active_liquidity_raw",
                    ],
                )
                writer.writeheader()
                writer.writerows(initial_rows)

        result = subprocess.run(
            [
                sys.executable,
                str(RECORDER_PATH),
                "--log",
                str(log_path),
                "--output",
                str(output_path),
                "--pending-output",
                str(pending_path),
                "--archive-dir",
                str(archive_dir),
                "--run-id",
                run_id,
                "--commit-sha",
                "abc123",
                "--check-status",
                check_status,
            ],
            capture_output=True,
            text=True,
            check=False,
        )

        rows = []
        if output_path.exists():
            with output_path.open(encoding="utf-8", newline="") as history:
                rows = list(csv.DictReader(history))
        return result, rows, output_path, archive_dir, pending_path

    def test_failed_check_preserves_a_measured_low_quote(self):
        result, rows, _, _, _ = self.run_recorder(
            "\n".join(
                (
                    "SEPOLIA_MONITOR_METRIC_BLOCK_NUMBER: 8123456",
                    "SEPOLIA_MONITOR_METRIC_QUOTE_LINK_WEI: 250000000000000000",
                    "SEPOLIA_MONITOR_METRIC_ACTIVE_LIQUIDITY: 98765",
                )
            ),
            "failed",
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["check_status"], "failed")
        self.assertEqual(rows[0]["quote_status"], "measured")
        self.assertEqual(rows[0]["quote_link_per_dai"], "0.250000000000000000")
        self.assertEqual(rows[0]["quote_link_wei"], "250000000000000000")
        self.assertEqual(rows[0]["block_number"], "8123456")
        self.assertEqual(rows[0]["active_liquidity_raw"], "98765")

    def test_failed_check_keeps_partial_metrics_and_marks_quote_unavailable(self):
        result, rows, _, _, _ = self.run_recorder(
            "\n".join(
                (
                    "SEPOLIA_MONITOR_METRIC_BLOCK_NUMBER: 8123457",
                    "SEPOLIA_MONITOR_METRIC_ACTIVE_LIQUIDITY: 12345",
                )
            ),
            "failed",
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["check_status"], "failed")
        self.assertEqual(rows[0]["block_number"], "8123457")
        self.assertEqual(rows[0]["active_liquidity_raw"], "12345")
        self.assertEqual(rows[0]["quote_status"], "unavailable")
        self.assertEqual(rows[0]["quote_link_per_dai"], "")
        self.assertEqual(rows[0]["quote_link_wei"], "")

    def test_failed_check_without_pool_data_records_unavailable_values(self):
        result, rows, _, _, _ = self.run_recorder("", "failed")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["check_status"], "failed")
        self.assertEqual(rows[0]["quote_status"], "unavailable")
        self.assertEqual(rows[0]["block_number"], "")
        self.assertEqual(rows[0]["quote_link_per_dai"], "")
        self.assertEqual(rows[0]["quote_link_wei"], "")
        self.assertEqual(rows[0]["active_liquidity_raw"], "")

    def test_successful_check_rejects_missing_required_metrics(self):
        result, rows, output_path, _, pending_path = self.run_recorder(
            "\n".join(
                (
                    "SEPOLIA_MONITOR_METRIC_BLOCK_NUMBER: 8123458",
                    "SEPOLIA_MONITOR_METRIC_QUOTE_LINK_WEI: 300000000000000000",
                )
            ),
            "passed",
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not log all expected metrics", result.stderr)
        self.assertEqual(rows, [])
        self.assertFalse(output_path.exists())
        self.assertFalse(pending_path.exists())

    def test_expired_months_are_compressed_and_removed_from_the_active_csv(self):
        current_month = datetime.now(timezone.utc).strftime("%Y-%m")
        old_rows = [
            {
                "recorded_at_utc": "2000-01-15T00:00:00Z",
                "run_id": "old-jan",
                "commit_sha": "old",
                "check_status": "passed",
                "block_number": "10",
                "quote_status": "measured",
                "quote_link_per_dai": "0.3",
                "quote_link_wei": "300000000000000000",
                "active_liquidity_raw": "100",
            },
            {
                "recorded_at_utc": "2000-02-15T00:00:00Z",
                "run_id": "old-feb",
                "commit_sha": "old",
                "check_status": "failed",
                "block_number": "",
                "quote_status": "unavailable",
                "quote_link_per_dai": "",
                "quote_link_wei": "",
                "active_liquidity_raw": "",
            },
            {
                "recorded_at_utc": f"{current_month}-01T00:00:00Z",
                "run_id": "recent",
                "commit_sha": "recent",
                "check_status": "passed",
                "block_number": "20",
                "quote_status": "measured",
                "quote_link_per_dai": "0.4",
                "quote_link_wei": "400000000000000000",
                "active_liquidity_raw": "200",
            },
        ]
        result, active_rows, _, archive_dir, pending_path = self.run_recorder(
            "SEPOLIA_MONITOR_METRIC_QUOTE_LINK_WEI: 400000000000000000",
            "failed",
            initial_rows=old_rows,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            [row["run_id"] for row in active_rows], ["recent", "run-123"]
        )
        with pending_path.open(encoding="utf-8", newline="") as history:
            pending_rows = list(csv.DictReader(history))
        self.assertEqual(
            [row["run_id"] for row in pending_rows],
            ["old-jan", "old-feb", "recent", "run-123"],
        )

        archive_paths = sorted(archive_dir.glob("*.csv.gz"))
        self.assertEqual(
            [path.name for path in archive_paths],
            [
                "sepolia-liquidity-archive-2000-01.csv.gz",
                "sepolia-liquidity-archive-2000-02.csv.gz",
            ],
        )
        archived_rows = []
        for path in archive_paths:
            with gzip.open(path, "rt", encoding="utf-8", newline="") as archive:
                archived_rows.extend(csv.DictReader(archive))
        self.assertEqual(
            [row["run_id"] for row in archived_rows], ["old-jan", "old-feb"]
        )

    def test_rerunning_a_run_id_does_not_duplicate_its_measurement(self):
        existing_row = {
            "recorded_at_utc": datetime.now(timezone.utc).strftime(
                "%Y-%m-%dT00:00:00Z"
            ),
            "run_id": "run-123",
            "commit_sha": "abc123",
            "check_status": "failed",
            "block_number": "",
            "quote_status": "unavailable",
            "quote_link_per_dai": "",
            "quote_link_wei": "",
            "active_liquidity_raw": "",
        }
        result, rows, _, _, _ = self.run_recorder(
            "",
            "failed",
            initial_rows=[existing_row],
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(rows, [existing_row])


if __name__ == "__main__":
    unittest.main()
