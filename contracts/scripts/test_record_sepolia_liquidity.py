import csv
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
RECORDER_PATH = REPOSITORY_ROOT / "scripts" / "record-sepolia-liquidity.py"


class SepoliaLiquidityRecorderTests(unittest.TestCase):
    def run_recorder(self, log_contents, check_status):
        temporary_directory = tempfile.TemporaryDirectory()
        self.addCleanup(temporary_directory.cleanup)
        directory = Path(temporary_directory.name)
        log_path = directory / "check.log"
        output_path = directory / "history.csv"
        log_path.write_text(log_contents, encoding="utf-8")

        result = subprocess.run(
            [
                sys.executable,
                str(RECORDER_PATH),
                "--log",
                str(log_path),
                "--output",
                str(output_path),
                "--run-id",
                "run-123",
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
        return result, rows, output_path

    def test_failed_check_preserves_a_measured_low_quote(self):
        result, rows, _ = self.run_recorder(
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
        result, rows, _ = self.run_recorder(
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
        result, rows, _ = self.run_recorder("", "failed")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["check_status"], "failed")
        self.assertEqual(rows[0]["quote_status"], "unavailable")
        self.assertEqual(rows[0]["block_number"], "")
        self.assertEqual(rows[0]["quote_link_per_dai"], "")
        self.assertEqual(rows[0]["quote_link_wei"], "")
        self.assertEqual(rows[0]["active_liquidity_raw"], "")

    def test_successful_check_rejects_missing_required_metrics(self):
        result, rows, output_path = self.run_recorder(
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


if __name__ == "__main__":
    unittest.main()
