import csv
import json
import os
import socket
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timezone
from io import StringIO
from pathlib import Path
from urllib.request import HTTPRedirectHandler
from unittest.mock import Mock, patch
from urllib.error import HTTPError, URLError

from team_alert import (
    AlertConfigurationError,
    assess_alert_transition,
    assess_heartbeat_alert_transition,
    assess_history_freshness,
    build_failure_payload,
    build_github_api_recovery_payload,
    build_heartbeat_recovery_payload,
    build_heartbeat_verification_failure_payload,
    build_missing_heartbeat_payload,
    build_recovery_payload,
    build_stale_payload,
    build_test_payload,
    main,
    validate_configuration,
    write_freshness_outputs,
)


SCRIPT_PATH = Path(__file__).with_name("team_alert.py")
RUN_URL = "https://github.com/example/project/actions/runs/42"
WEBHOOK_URL = "https://hooks.example.invalid/services/private-webhook-token"


class TeamAlertPayloadTests(unittest.TestCase):
    def test_failure_payloads_match_each_provider_format(self):
        expected = {
            "slack": {"text"},
            "discord": {"content"},
            "teams": {"@type", "@context", "summary", "themeColor", "title", "text"},
        }
        for provider, expected_keys in expected.items():
            with self.subTest(provider=provider):
                payload = build_failure_payload(
                    provider,
                    "Sepolia monitor",
                    "refs/heads/main",
                    "1234567890abcdef",
                    RUN_URL,
                )
                self.assertEqual(set(payload), expected_keys)
                self.assertIn("Sepolia liquidity check failed", json.dumps(payload))
                self.assertIn(RUN_URL, json.dumps(payload))
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

        teams = build_failure_payload(
            "teams", "Sepolia monitor", "refs/heads/main", "1234567890abcdef", RUN_URL
        )
        self.assertEqual(teams["@type"], "MessageCard")
        self.assertEqual(teams["@context"], "http://schema.org/extensions")
        self.assertEqual(teams["themeColor"], "D92D20")

    def test_test_payloads_are_labeled_and_disclose_no_sepolia_check(self):
        for provider, message_key in (
            ("slack", "text"),
            ("discord", "content"),
            ("teams", "text"),
        ):
            with self.subTest(provider=provider):
                payload = build_test_payload(provider, RUN_URL)
                self.assertIn("TEST ALERT", json.dumps(payload))
                self.assertIn("No Sepolia check was run.", payload[message_key])
                self.assertIn(RUN_URL, json.dumps(payload))
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

    def test_stale_payloads_include_age_threshold_and_run_link(self):
        for provider, message_key in (
            ("slack", "text"),
            ("discord", "content"),
            ("teams", "text"),
        ):
            with self.subTest(provider=provider):
                payload = build_stale_payload(
                    provider,
                    "2026-10-01T00:00:00Z",
                    "24.00",
                    "12",
                    RUN_URL,
                )
                message = payload[message_key]
                self.assertIn("Sepolia liquidity monitoring is stale", message)
                self.assertIn("24.00 hours ago", message)
                self.assertIn("freshness limit 12 hours", message)
                self.assertIn("scheduled workflow", message)
                self.assertIn(RUN_URL, message)
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

    def test_missing_heartbeat_payloads_link_to_the_affected_workflow(self):
        workflow_url = (
            "https://github.com/example/project/actions/workflows/"
            "check-sepolia-liquidity.yml"
        )
        for provider, message_key in (
            ("slack", "text"),
            ("discord", "content"),
            ("teams", "text"),
        ):
            with self.subTest(provider=provider):
                payload = build_missing_heartbeat_payload(
                    provider,
                    "2026-10-02T00:00:00Z",
                    "9.25",
                    "8",
                    workflow_url,
                )
                message = payload[message_key]
                self.assertIn("scheduled monitor heartbeat is missing", message)
                self.assertIn("2026-10-02T00:00:00Z", message)
                self.assertIn("9.25 hours ago", message)
                self.assertIn("limit 8 hours", message)
                self.assertIn("starting or succeeding", message)
                self.assertIn(workflow_url, message)
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

        missing_history = build_missing_heartbeat_payload(
            "slack", "", "unknown", "8", workflow_url
        )
        self.assertIn(
            "No successful scheduled run has been recorded.",
            missing_history["text"],
        )
        self.assertIn(workflow_url, missing_history["text"])

    def test_heartbeat_recovery_payloads_link_to_the_monitor_workflow(self):
        workflow_url = (
            "https://github.com/example/project/actions/workflows/"
            "check-sepolia-liquidity.yml"
        )
        for provider, message_key in (
            ("slack", "text"),
            ("discord", "content"),
            ("teams", "text"),
        ):
            with self.subTest(provider=provider):
                payload = build_heartbeat_recovery_payload(
                    provider,
                    "2026-10-02T00:00:00Z",
                    workflow_url,
                )
                message = payload[message_key]
                self.assertIn("scheduled monitor heartbeat has recovered", message)
                self.assertIn("2026-10-02T00:00:00Z", message)
                self.assertIn(workflow_url, message)
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

    def test_github_api_recovery_payloads_are_distinct_from_heartbeat_recovery(self):
        watchdog_url = (
            "https://github.com/example/project/actions/workflows/"
            "watch-sepolia-monitor.yml"
        )
        for provider, message_key in (
            ("slack", "text"),
            ("discord", "content"),
            ("teams", "text"),
        ):
            with self.subTest(provider=provider):
                payload = build_github_api_recovery_payload(
                    provider,
                    watchdog_url,
                )
                message = payload[message_key]
                self.assertIn("GitHub API access has recovered", message)
                self.assertIn("separate from the monitor heartbeat status", message)
                self.assertIn(watchdog_url, message)
                self.assertNotIn("heartbeat has recovered", message)
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

    def test_heartbeat_verification_failure_payloads_are_distinct_and_actionable(self):
        workflow_url = (
            "https://github.com/example/project/actions/workflows/"
            "check-sepolia-liquidity.yml"
        )
        for provider, message_key in (
            ("slack", "text"),
            ("discord", "content"),
            ("teams", "text"),
        ):
            with self.subTest(provider=provider):
                payload = build_heartbeat_verification_failure_payload(
                    provider,
                    workflow_url,
                )
                message = payload[message_key]
                self.assertIn("heartbeat could not be verified", message)
                self.assertIn(
                    "does not confirm that the heartbeat is missing",
                    message,
                )
                self.assertIn("GitHub API availability", message)
                self.assertIn(workflow_url, message)
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

    def test_heartbeat_verification_failure_cli_writes_an_actionable_payload(self):
        workflow_url = (
            "https://github.com/example/project/actions/workflows/"
            "check-sepolia-liquidity.yml"
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "payload.json"
            environment = os.environ.copy()
            environment.update(
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                    "MONITORED_WORKFLOW_URL": workflow_url,
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "heartbeat-verification-failure",
                    "--output",
                    str(output_path),
                ],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            payload_json = output_path.read_text(encoding="utf-8")
            payload = json.loads(payload_json)
            self.assertIn("heartbeat could not be verified", payload["text"])
            self.assertIn(
                "does not confirm that the heartbeat is missing",
                payload["text"],
            )
            self.assertIn(workflow_url, payload["text"])
            self.assertNotIn(WEBHOOK_URL, payload_json)

    def test_missing_heartbeat_cli_writes_an_actionable_payload(self):
        workflow_url = (
            "https://github.com/example/project/actions/workflows/"
            "check-sepolia-liquidity.yml"
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "payload.json"
            environment = os.environ.copy()
            environment.update(
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                    "LAST_SUCCESSFUL_RUN_AT": "",
                    "SUCCESSFUL_RUN_AGE_HOURS": "unknown",
                    "SEPOLIA_MONITOR_MAX_AGE_HOURS": "8",
                    "MONITORED_WORKFLOW_URL": workflow_url,
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "missing-heartbeat",
                    "--output",
                    str(output_path),
                ],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            payload_json = output_path.read_text(encoding="utf-8")
            payload = json.loads(payload_json)
            self.assertIn("No successful scheduled run", payload["text"])
            self.assertIn(
                "Check why scheduled runs are not starting",
                payload["text"],
            )
            self.assertIn(workflow_url, payload["text"])
            self.assertNotIn(WEBHOOK_URL, payload_json)

    def test_recovery_payloads_identify_the_fresh_measurement(self):
        for provider, message_key in (
            ("slack", "text"),
            ("discord", "content"),
            ("teams", "text"),
        ):
            with self.subTest(provider=provider):
                payload = build_recovery_payload(
                    provider,
                    "2026-10-02T00:00:00Z",
                    RUN_URL,
                )
                message = payload[message_key]
                self.assertIn("monitoring has recovered", message)
                self.assertIn("fresh measurement", message)
                self.assertIn("2026-10-02T00:00:00Z", message)
                self.assertIn(RUN_URL, message)
                self.assertNotIn(WEBHOOK_URL, json.dumps(payload))

    def test_stale_alert_cli_writes_an_actionable_payload_without_webhook_details(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "payload.json"
            environment = os.environ.copy()
            environment.update(
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                    "LAST_MEASUREMENT_AT": "2026-10-01T00:00:00Z",
                    "MEASUREMENT_AGE_HOURS": "24.00",
                    "SEPOLIA_LIQUIDITY_MAX_AGE_HOURS": "12",
                    "WORKFLOW_RUN_URL": RUN_URL,
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "stale",
                    "--output",
                    str(output_path),
                ],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            payload_json = output_path.read_text(encoding="utf-8")
            payload = json.loads(payload_json)
            self.assertIn("24.00 hours ago", payload["text"])
            self.assertIn("Check the scheduled workflow", payload["text"])
            self.assertIn(RUN_URL, payload["text"])
            self.assertNotIn(WEBHOOK_URL, payload_json)
            self.assertNotIn(WEBHOOK_URL, result.stdout + result.stderr)

    def test_heartbeat_recovery_cli_writes_an_actionable_payload(self):
        workflow_url = (
            "https://github.com/example/project/actions/workflows/"
            "check-sepolia-liquidity.yml"
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "payload.json"
            environment = os.environ.copy()
            environment.update(
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                    "LAST_SUCCESSFUL_RUN_AT": "2026-10-02T00:00:00Z",
                    "MONITORED_WORKFLOW_URL": workflow_url,
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "heartbeat-recovery",
                    "--output",
                    str(output_path),
                ],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            payload_json = output_path.read_text(encoding="utf-8")
            payload = json.loads(payload_json)
            self.assertIn("heartbeat has recovered", payload["text"])
            self.assertIn("2026-10-02T00:00:00Z", payload["text"])
            self.assertIn(workflow_url, payload["text"])
            self.assertNotIn(WEBHOOK_URL, payload_json)

    def test_github_api_recovery_cli_writes_a_separate_actionable_payload(self):
        watchdog_url = (
            "https://github.com/example/project/actions/workflows/"
            "watch-sepolia-monitor.yml"
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "payload.json"
            environment = os.environ.copy()
            environment.update(
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                    "WATCHDOG_WORKFLOW_URL": watchdog_url,
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "github-api-recovery",
                    "--output",
                    str(output_path),
                ],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            payload_json = output_path.read_text(encoding="utf-8")
            payload = json.loads(payload_json)
            self.assertIn("GitHub API access has recovered", payload["text"])
            self.assertIn("separate from the monitor heartbeat status", payload["text"])
            self.assertIn(watchdog_url, payload["text"])
            self.assertNotIn(WEBHOOK_URL, payload_json)

    def test_recovery_alert_cli_writes_measurement_and_run_link(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "payload.json"
            environment = os.environ.copy()
            environment.update(
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                    "LAST_MEASUREMENT_AT": "2026-10-02T00:00:00Z",
                    "WORKFLOW_RUN_URL": RUN_URL,
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "recovery",
                    "--output",
                    str(output_path),
                ],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            payload_json = output_path.read_text(encoding="utf-8")
            payload = json.loads(payload_json)
            self.assertIn("monitoring has recovered", payload["text"])
            self.assertIn("2026-10-02T00:00:00Z", payload["text"])
            self.assertIn(RUN_URL, payload["text"])
            self.assertNotIn(WEBHOOK_URL, payload_json)

    def test_stale_history_becomes_fresh_when_a_new_measurement_is_recorded(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            csv_path = Path(temp_dir) / "history.csv"
            state_path = Path(temp_dir) / "alert-state.json"
            fields = [
                "recorded_at_utc",
                "run_id",
                "check_status",
                "block_number",
                "quote_status",
                "quote_link_wei",
                "active_liquidity_raw",
            ]
            with csv_path.open("w", encoding="utf-8", newline="") as history:
                writer = csv.DictWriter(history, fieldnames=fields)
                writer.writeheader()
                writer.writerow(
                    {
                        "recorded_at_utc": "2026-10-01T00:00:00Z",
                        "run_id": "before-outage",
                        "check_status": "passed",
                        "block_number": "8123456",
                        "quote_status": "measured",
                        "quote_link_wei": "400000000000000000",
                        "active_liquidity_raw": "100",
                    }
                )

            now = datetime(2026, 10, 2, 0, 0, tzinfo=timezone.utc)
            stale = assess_alert_transition(
                csv_path, 12, state_path, now=now
            )
            self.assertTrue(stale["stale"])
            self.assertTrue(stale["stale_alert_due"])
            self.assertFalse(stale["recovered"])
            self.assertEqual(stale["measurement_age_hours"], "24.00")
            self.assertEqual(
                json.loads(state_path.read_text(encoding="utf-8")),
                {"schema_version": 1, "stale": True},
            )

            with csv_path.open("a", encoding="utf-8", newline="") as history:
                writer = csv.DictWriter(history, fieldnames=fields)
                writer.writerow(
                    {
                        "recorded_at_utc": "2026-10-02T00:00:00Z",
                        "run_id": "after-outage",
                        "check_status": "passed",
                        "block_number": "8124000",
                        "quote_status": "measured",
                        "quote_link_wei": "410000000000000000",
                        "active_liquidity_raw": "110",
                    }
                )

            recovered = assess_alert_transition(
                csv_path, 12, state_path, now=now
            )
            self.assertFalse(recovered["stale"])
            self.assertFalse(recovered["stale_alert_due"])
            self.assertTrue(recovered["recovered"])
            self.assertEqual(
                recovered["latest_measurement_at"],
                "2026-10-02T00:00:00Z",
            )
            output_path = Path(temp_dir) / "github-output.txt"
            write_freshness_outputs(output_path, recovered)
            self.assertIn("measurements_stale=false\n", output_path.read_text())
            self.assertIn("stale_alert_due=false\n", output_path.read_text())
            self.assertIn("measurements_recovered=true\n", output_path.read_text())
            self.assertEqual(
                json.loads(state_path.read_text(encoding="utf-8")),
                {"schema_version": 1, "stale": False},
            )

    def test_repeated_stale_runs_do_not_repeat_the_alert_and_state_survives_cli_runs(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            csv_path = Path(temp_dir) / "history.csv"
            state_path = Path(temp_dir) / "alert-state.json"
            output_path = Path(temp_dir) / "github-output.txt"
            csv_path.write_text(
                "recorded_at_utc,block_number,quote_status,quote_link_wei,active_liquidity_raw\n"
                "2000-01-01T00:00:00Z,1,measured,400000000000000000,100\n",
                encoding="utf-8",
            )

            command = [
                sys.executable,
                str(SCRIPT_PATH),
                "--kind",
                "freshness",
                "--csv",
                str(csv_path),
                "--state",
                str(state_path),
                "--max-age-hours",
                "12",
                "--github-output",
                str(output_path),
            ]
            for expected_due in ("true", "false", "false"):
                result = subprocess.run(
                    command,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(
                    f"stale_alert_due={expected_due}\n",
                    output_path.read_text(encoding="utf-8"),
                )
                output_path.write_text("", encoding="utf-8")

            stored_state = state_path.read_text(encoding="utf-8")
            self.assertEqual(
                json.loads(stored_state),
                {"schema_version": 1, "stale": True},
            )
            self.assertNotIn("webhook", stored_state.lower())

    def test_heartbeat_alerts_only_on_state_transitions_across_cli_runs(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            state_path = Path(temp_dir) / "heartbeat-alert-state.json"
            output_path = Path(temp_dir) / "github-output.txt"
            command = [
                sys.executable,
                str(SCRIPT_PATH),
                "--kind",
                "heartbeat",
                "--state",
                str(state_path),
                "--github-output",
                str(output_path),
            ]

            cases = (
                ("true", "true", "false", True),
                ("true", "false", "false", True),
                ("false", "false", "true", False),
                ("false", "false", "false", False),
                ("true", "true", "false", True),
            )
            for missing, alert_due, recovered, saved_missing in cases:
                with self.subTest(missing=missing, alert_due=alert_due):
                    result = subprocess.run(
                        [*command, "--missing", missing],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    output = output_path.read_text(encoding="utf-8")
                    self.assertIn(
                        f"heartbeat_alert_due={alert_due}\n",
                        output,
                    )
                    self.assertIn(
                        f"heartbeat_recovered={recovered}\n",
                        output,
                    )
                    self.assertEqual(
                        json.loads(
                            state_path.read_text(encoding="utf-8")
                        ),
                        {
                            "schema_version": 1,
                            "missing_heartbeat": saved_missing,
                            "github_api_verification_failed": False,
                        },
                    )
                    output_path.write_text("", encoding="utf-8")

    def test_github_api_recovery_is_emitted_once_per_failure_to_success_transition(
        self,
    ):
        with tempfile.TemporaryDirectory() as temp_dir:
            state_path = Path(temp_dir) / "watchdog-state.json"
            output_path = Path(temp_dir) / "github-output.txt"
            state_path.write_text(
                '{"schema_version": 1, "missing_heartbeat": true}\n',
                encoding="utf-8",
            )
            command = [
                sys.executable,
                str(SCRIPT_PATH),
                "--kind",
                "github-api-verification",
                "--state",
                str(state_path),
                "--github-output",
                str(output_path),
            ]

            for verification_failed, recovered in (
                ("true", "false"),
                ("true", "false"),
                ("false", "true"),
                ("false", "false"),
            ):
                with self.subTest(
                    verification_failed=verification_failed,
                    recovered=recovered,
                ):
                    result = subprocess.run(
                        [
                            *command,
                            "--verification-failed",
                            verification_failed,
                        ],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(
                        output_path.read_text(encoding="utf-8"),
                        f"github_api_recovered={recovered}\n",
                    )
                    saved_state = json.loads(
                        state_path.read_text(encoding="utf-8")
                    )
                    self.assertTrue(saved_state["missing_heartbeat"])
                    self.assertEqual(
                        saved_state["github_api_verification_failed"],
                        verification_failed == "true",
                    )
                    output_path.write_text("", encoding="utf-8")

    def test_failed_heartbeat_notifications_retry_without_replacing_saved_state(self):
        cases = (
            {
                "name": "missing heartbeat",
                "saved_missing": False,
                "observed_missing": True,
                "due_output": "heartbeat_alert_due=true\n",
                "other_output": "heartbeat_recovered=false\n",
                "payload": build_missing_heartbeat_payload(
                    "slack",
                    "2026-10-02T00:00:00Z",
                    "9.25",
                    "8",
                    RUN_URL,
                ),
            },
            {
                "name": "heartbeat recovery",
                "saved_missing": True,
                "observed_missing": False,
                "due_output": "heartbeat_recovered=true\n",
                "other_output": "heartbeat_alert_due=false\n",
                "payload": build_heartbeat_recovery_payload(
                    "slack",
                    "2026-10-02T00:00:00Z",
                    RUN_URL,
                ),
            },
        )

        for case in cases:
            with self.subTest(transition=case["name"]):
                with tempfile.TemporaryDirectory() as temp_dir:
                    root = Path(temp_dir)
                    saved_state_path = root / "saved-state.json"
                    saved_state_path.write_text(
                        json.dumps(
                            {
                                "schema_version": 1,
                                "missing_heartbeat": case["saved_missing"],
                            }
                        )
                        + "\n",
                        encoding="utf-8",
                    )

                    def run_watchdog_pass(delivery_succeeds):
                        runner_state_path = root / "runner-state.json"
                        runner_state_path.write_bytes(saved_state_path.read_bytes())
                        output_path = root / "github-output.txt"
                        command = [
                            sys.executable,
                            str(SCRIPT_PATH),
                            "--kind",
                            "heartbeat",
                            "--missing",
                            str(case["observed_missing"]).lower(),
                            "--state",
                            str(runner_state_path),
                            "--github-output",
                            str(output_path),
                        ]
                        transition_result = subprocess.run(
                            command,
                            capture_output=True,
                            text=True,
                            check=False,
                        )
                        self.assertEqual(
                            transition_result.returncode,
                            0,
                            transition_result.stderr,
                        )
                        outputs = output_path.read_text(encoding="utf-8")
                        self.assertIn(case["due_output"], outputs)
                        self.assertIn(case["other_output"], outputs)

                        payload_path = root / "alert-payload.json"
                        payload_path.write_text(
                            json.dumps(case["payload"]),
                            encoding="utf-8",
                        )
                        with patch(
                            "sys.argv",
                            [
                                "team_alert.py",
                                "--send",
                                "--input",
                                str(payload_path),
                            ],
                        ):
                            with patch.dict(
                                os.environ,
                                {
                                    "TEAM_ALERT_PROVIDER": "slack",
                                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                                },
                            ):
                                with patch(
                                    "team_alert.deliver_webhook",
                                    return_value=delivery_succeeds,
                                ) as deliver_webhook:
                                    send_result = main()

                        self.assertEqual(send_result, 0 if delivery_succeeds else 1)
                        deliver_webhook.assert_called_once_with(
                            "slack",
                            WEBHOOK_URL,
                            str(payload_path),
                        )
                        if delivery_succeeds:
                            saved_state_path.write_bytes(
                                runner_state_path.read_bytes()
                            )

                    run_watchdog_pass(delivery_succeeds=False)
                    self.assertEqual(
                        json.loads(saved_state_path.read_text(encoding="utf-8"))[
                            "missing_heartbeat"
                        ],
                        case["saved_missing"],
                    )

                    run_watchdog_pass(delivery_succeeds=True)
                    self.assertEqual(
                        json.loads(saved_state_path.read_text(encoding="utf-8"))[
                            "missing_heartbeat"
                        ],
                        case["observed_missing"],
                    )

    def test_corrupt_heartbeat_state_fails_instead_of_resetting_the_latch(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            state_path = Path(temp_dir) / "heartbeat-alert-state.json"
            state_path.write_text(
                '{"schema_version": 1, "missing_heartbeat": "yes"}\n',
                encoding="utf-8",
            )

            with self.assertRaisesRegex(
                ValueError, "saved heartbeat alert state"
            ):
                assess_heartbeat_alert_transition(True, state_path)

    def test_history_without_a_measurement_does_not_send_a_recovery_notice(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            csv_path = Path(temp_dir) / "history.csv"
            state_path = Path(temp_dir) / "alert-state.json"
            csv_path.write_text(
                "recorded_at_utc,block_number,quote_status,quote_link_wei,active_liquidity_raw\n",
                encoding="utf-8",
            )
            state_path.write_text(
                '{"schema_version": 1, "stale": true}\n',
                encoding="utf-8",
            )

            freshness = assess_alert_transition(csv_path, 12, state_path)

            self.assertTrue(freshness["stale"])
            self.assertFalse(freshness["stale_alert_due"])
            self.assertFalse(freshness["recovered"])
            self.assertEqual(
                json.loads(state_path.read_text(encoding="utf-8")),
                {"schema_version": 1, "stale": True},
            )

    def test_invalid_saved_alert_state_fails_instead_of_resetting_the_latch(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            csv_path = Path(temp_dir) / "history.csv"
            state_path = Path(temp_dir) / "alert-state.json"
            csv_path.write_text(
                "recorded_at_utc,block_number,quote_status,quote_link_wei,active_liquidity_raw\n"
                "2000-01-01T00:00:00Z,1,measured,400000000000000000,100\n",
                encoding="utf-8",
            )
            state_path.write_text('{"schema_version": 1, "stale": "yes"}')

            with self.assertRaisesRegex(ValueError, "saved measurement alert state"):
                assess_alert_transition(csv_path, 12, state_path)

    def test_recent_failure_without_measurements_does_not_refresh_history(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            csv_path = Path(temp_dir) / "history.csv"
            csv_path.write_text(
                "recorded_at_utc,block_number,quote_status,quote_link_wei,active_liquidity_raw\n"
                "2026-10-01T00:00:00Z,8123456,measured,400000000000000000,100\n"
                "2026-10-02T00:00:00Z,,unavailable,,\n",
                encoding="utf-8",
            )
            freshness = assess_history_freshness(
                csv_path,
                12,
                now=datetime(2026, 10, 2, 0, 0, tzinfo=timezone.utc),
            )

        self.assertTrue(freshness["stale"])
        self.assertEqual(
            freshness["latest_measurement_at"],
            "2026-10-01T00:00:00Z",
        )

    def test_empty_history_and_exact_freshness_limit_do_not_alert(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            csv_path = Path(temp_dir) / "history.csv"
            csv_path.write_text(
                "recorded_at_utc,block_number,quote_status,quote_link_wei,active_liquidity_raw\n",
                encoding="utf-8",
            )
            now = datetime(2026, 10, 2, 12, 0, tzinfo=timezone.utc)
            empty_history = assess_history_freshness(csv_path, 12, now=now)
            self.assertFalse(empty_history["stale"])
            self.assertEqual(empty_history["latest_measurement_at"], "")

            csv_path.write_text(
                "recorded_at_utc,block_number,quote_status,quote_link_wei,active_liquidity_raw\n"
                "2026-10-02T00:00:00Z,8123456,measured,400000000000000000,100\n",
                encoding="utf-8",
            )
            at_limit = assess_history_freshness(csv_path, 12, now=now)
            self.assertFalse(at_limit["stale"])
            after_limit = assess_history_freshness(
                csv_path,
                12,
                now=datetime(2026, 10, 2, 12, 0, 1, tzinfo=timezone.utc),
            )
            self.assertTrue(after_limit["stale"])

    def test_freshness_cli_emits_the_stale_status_for_the_workflow(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            csv_path = Path(temp_dir) / "history.csv"
            csv_path.write_text(
                "recorded_at_utc,block_number,quote_status,quote_link_wei,active_liquidity_raw\n"
                "2000-01-01T00:00:00Z,1,measured,400000000000000000,100\n",
                encoding="utf-8",
            )
            output_path = Path(temp_dir) / "github-output.txt"
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "freshness",
                    "--csv",
                    str(csv_path),
                    "--state",
                    str(Path(temp_dir) / "alert-state.json"),
                    "--max-age-hours",
                    "12",
                    "--github-output",
                    str(output_path),
                ],
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            outputs = output_path.read_text(encoding="utf-8")
            self.assertIn("measurements_stale=true\n", outputs)
            self.assertIn(
                "latest_measurement_at=2000-01-01T00:00:00Z\n",
                outputs,
            )

    def test_teams_escapes_untrusted_failure_details(self):
        payload = build_failure_payload(
            "teams",
            "<workflow>",
            "refs/<feature>",
            "1234567890abcdef",
            RUN_URL + "?value=<unsafe>",
        )
        self.assertIn("&lt;workflow&gt;", payload["text"])
        self.assertIn("refs/&lt;feature&gt;", payload["text"])
        self.assertIn("&lt;unsafe&gt;", payload["text"])

    def test_invalid_provider_and_webhook_are_rejected(self):
        invalid_urls = (
            "",
            "http://hooks.example.invalid/token",
            "https:///missing-host",
            "https://user:password@hooks.example.invalid/token",
            "https://hooks.example.invalid:99999/token",
            " https://hooks.example.invalid/token",
            "https://hooks.example.invalid/token ",
        )
        for invalid_url in invalid_urls:
            with self.subTest(webhook=invalid_url):
                with self.assertRaises(AlertConfigurationError):
                    validate_configuration("slack", invalid_url)
        with self.assertRaises(AlertConfigurationError):
            validate_configuration("pager", WEBHOOK_URL)

    def test_payload_cli_writes_message_without_webhook_details(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "payload.json"
            environment = os.environ.copy()
            environment.update(
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                    "WORKFLOW_RUN_URL": RUN_URL,
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--kind",
                    "test",
                    "--output",
                    str(output_path),
                ],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            payload_json = output_path.read_text(encoding="utf-8")
            payload = json.loads(payload_json)
            self.assertEqual(set(payload), {"text"})
            self.assertIn("TEST ALERT", payload["text"])
            self.assertNotIn(WEBHOOK_URL, payload_json)
            self.assertNotIn(WEBHOOK_URL, result.stdout + result.stderr)

    def test_configuration_errors_never_print_webhook_url(self):
        cases = (
            {"TEAM_ALERT_PROVIDER": "unknown", "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL},
            {
                "TEAM_ALERT_PROVIDER": "slack",
                "TEAM_ALERT_WEBHOOK_URL": (
                    "http://invalid.invalid/" + WEBHOOK_URL.rsplit("/", 1)[-1]
                ),
            },
        )
        for overrides in cases:
            with self.subTest(provider=overrides["TEAM_ALERT_PROVIDER"]):
                with tempfile.TemporaryDirectory() as temp_dir:
                    output_path = Path(temp_dir) / "payload.json"
                    environment = os.environ.copy()
                    environment.update(overrides)
                    environment["WORKFLOW_RUN_URL"] = RUN_URL
                    result = subprocess.run(
                        [
                            sys.executable,
                            str(SCRIPT_PATH),
                            "--kind",
                            "test",
                            "--output",
                            str(output_path),
                        ],
                        env=environment,
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertNotIn(
                        overrides["TEAM_ALERT_WEBHOOK_URL"],
                        result.stdout + result.stderr,
                    )
                    self.assertFalse(output_path.exists())


class TeamAlertDeliveryTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.payload_path = Path(self.temp_dir.name) / "payload.json"
        self.payload_path.write_text('{"text":"test alert"}', encoding="utf-8")

    def tearDown(self):
        self.temp_dir.cleanup()

    def run_send(self, provider="slack"):
        with patch(
            "sys.argv",
            ["team_alert.py", "--send", "--input", str(self.payload_path)],
        ):
            with patch.dict(
                os.environ,
                {
                    "TEAM_ALERT_PROVIDER": provider,
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                },
            ):
                return main()

    def test_invalid_json_payloads_fail_before_opening_the_webhook(self):
        invalid_payloads = (
            ("empty", b""),
            ("malformed", b'{"text":"private alert content"'),
            ("non-standard constant", b'{"text":NaN}'),
        )
        for case, payload in invalid_payloads:
            with self.subTest(case=case):
                self.payload_path.write_bytes(payload)
                stdout = StringIO()
                stderr = StringIO()
                with patch("team_alert.build_opener") as mocked_build_opener:
                    with redirect_stdout(stdout), redirect_stderr(stderr):
                        result = self.run_send()

                self.assertEqual(result, 1)
                mocked_build_opener.assert_not_called()
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(
                    stderr.getvalue().strip(),
                    "Failed to deliver the alert; webhook details were withheld.",
                )
                self.assertNotIn(WEBHOOK_URL, stdout.getvalue() + stderr.getvalue())
                if payload:
                    self.assertNotIn(
                        payload.decode("utf-8", errors="replace"),
                        stdout.getvalue() + stderr.getvalue(),
                    )

    def test_http_error_reports_only_the_provider_status_not_webhook_details(self):
        http_error = HTTPError(
            WEBHOOK_URL,
            503,
            f"Service unavailable at {WEBHOOK_URL}",
            hdrs={"X-Provider-Debug": f"private response for {WEBHOOK_URL}"},
            fp=None,
        )
        stderr = StringIO()
        with patch("team_alert.build_opener") as mocked_build_opener:
            mocked_build_opener.return_value.open.side_effect = http_error
            with patch("team_alert.time.sleep") as sleep, redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 1)
        mocked_build_opener.return_value.open.assert_called_once()
        sleep.assert_not_called()
        self.assertEqual(
            stderr.getvalue().strip(),
            "The alert provider rejected the request (HTTP 503); "
            "webhook details were withheld.",
        )
        self.assertNotIn(WEBHOOK_URL, stderr.getvalue())
        self.assertNotIn("Service unavailable", stderr.getvalue())
        self.assertNotIn("private response", stderr.getvalue())

    def test_redirect_responses_fail_generically_without_following_them(self):
        redirect_url = (
            "https://hooks.example.invalid/redirected/private-webhook-token"
        )
        for status in (301, 302, 303, 307, 308):
            with self.subTest(status=status):
                http_error = HTTPError(
                    WEBHOOK_URL,
                    status,
                    "Redirect",
                    {"Location": redirect_url},
                    fp=None,
                )
                opener = Mock()
                opener.open.side_effect = http_error
                stderr = StringIO()

                with patch("team_alert.build_opener") as mocked_build_opener:
                    mocked_build_opener.return_value = opener
                    with redirect_stderr(stderr):
                        result = self.run_send()

                self.assertEqual(result, 1)
                self.assertEqual(
                    stderr.getvalue().strip(),
                    f"The alert provider rejected the request (HTTP {status}); "
                    "webhook details were withheld.",
                )
                self.assertNotIn(WEBHOOK_URL, stderr.getvalue())
                self.assertNotIn(redirect_url, stderr.getvalue())
                mocked_build_opener.assert_called_once()
                redirect_handler = mocked_build_opener.call_args.args[0]
                request = Mock()
                request.get_method.return_value = "POST"
                self.assertIsInstance(redirect_handler, HTTPRedirectHandler)
                self.assertIsNone(
                    redirect_handler.redirect_request(
                        request,
                        None,
                        status,
                        "Redirect",
                        {"Location": redirect_url},
                        redirect_url,
                    )
                )
                opener.open.assert_called_once()

    def test_untrusted_http_error_status_is_not_echoed(self):
        http_error = HTTPError(
            WEBHOOK_URL,
            f"503 {WEBHOOK_URL}",
            f"private provider response at {WEBHOOK_URL}",
            hdrs=None,
            fp=None,
        )
        stderr = StringIO()
        with patch("team_alert.build_opener") as mocked_build_opener:
            mocked_build_opener.return_value.open.side_effect = http_error
            with redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 1)
        self.assertEqual(
            stderr.getvalue().strip(),
            "The alert provider rejected the request; "
            "webhook details were withheld.",
        )
        self.assertNotIn(WEBHOOK_URL, stderr.getvalue())
        self.assertNotIn("private provider response", stderr.getvalue())

    def test_timeout_fails_without_retry_with_generic_output_and_no_webhook_url(self):
        stderr = StringIO()
        with patch(
            "team_alert.build_opener"
        ) as mocked_build_opener:
            mocked_build_opener.return_value.open.side_effect = TimeoutError(
                f"timed out connecting to {WEBHOOK_URL}"
            )
            with patch("team_alert.time.sleep") as sleep, redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 1)
        self.assertEqual(stderr.getvalue().strip(), (
            "Failed to deliver the alert; webhook details were withheld."
        ))
        self.assertNotIn(WEBHOOK_URL, stderr.getvalue())
        mocked_build_opener.return_value.open.assert_called_once()
        sleep.assert_not_called()

    def test_connection_reset_fails_without_retry(self):
        opener = Mock()
        opener.open.side_effect = URLError(
            ConnectionResetError(104, f"Connection reset by peer: {WEBHOOK_URL}")
        )
        stderr = StringIO()
        with patch("team_alert.build_opener", return_value=opener), patch(
            "team_alert.time.sleep"
        ) as sleep, redirect_stderr(stderr):
            result = self.run_send()

        self.assertEqual(result, 1)
        opener.open.assert_called_once()
        sleep.assert_not_called()
        self.assertEqual(
            stderr.getvalue().strip(),
            "Failed to deliver the alert; webhook details were withheld.",
        )
        self.assertNotIn(WEBHOOK_URL, stderr.getvalue())

    def test_connection_and_dns_failures_retry_then_fail_generically(self):
        failures = (
            (
                "connection refused",
                URLError(
                    ConnectionRefusedError(
                        111, f"Connection refused for {WEBHOOK_URL}"
                    )
                ),
            ),
            (
                "DNS lookup failed",
                URLError(
                    socket.gaierror(
                        -2, f"Name or service not known: {WEBHOOK_URL}"
                    )
                ),
            ),
        )
        for failure_name, failure in failures:
            with self.subTest(failure=failure_name):
                stdout = StringIO()
                stderr = StringIO()
                with patch("team_alert.build_opener") as mocked_build_opener:
                    mocked_build_opener.return_value.open.side_effect = failure
                    with patch("team_alert.time.sleep") as sleep, redirect_stdout(
                        stdout
                    ), redirect_stderr(stderr):
                        result = self.run_send()

                self.assertEqual(result, 1)
                self.assertEqual(mocked_build_opener.return_value.open.call_count, 3)
                self.assertEqual(sleep.call_count, 2)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(
                    stderr.getvalue().strip(),
                    "Failed to deliver the alert; webhook details were withheld.",
                )
                self.assertNotIn(WEBHOOK_URL, stdout.getvalue() + stderr.getvalue())

    def test_connection_and_dns_failures_can_recover_on_a_later_attempt(self):
        failures = (
            (
                "connection refused",
                URLError(
                    ConnectionRefusedError(
                        111, f"Connection refused for {WEBHOOK_URL}"
                    )
                ),
            ),
            (
                "DNS lookup failed",
                URLError(
                    socket.gaierror(
                        -2, f"Name or service not known: {WEBHOOK_URL}"
                    )
                ),
            ),
        )
        for failure_name, failure in failures:
            with self.subTest(failure=failure_name):
                response = Mock()
                response.getcode.return_value = 200
                response.read.return_value = b"ok"
                response.__enter__ = Mock(return_value=response)
                response.__exit__ = Mock(return_value=False)
                opener = Mock()
                opener.open.side_effect = [failure, response]
                stdout = StringIO()
                stderr = StringIO()

                with patch(
                    "team_alert.build_opener",
                    return_value=opener,
                ), patch("team_alert.time.sleep") as sleep, redirect_stdout(
                    stdout
                ), redirect_stderr(stderr):
                    result = self.run_send()

                self.assertEqual(result, 0)
                self.assertEqual(opener.open.call_count, 2)
                sleep.assert_called_once_with(0.25)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(stderr.getvalue(), "")

    def test_retry_after_network_failure_still_requires_exact_acknowledgement(self):
        failures = (
            (
                "connection refused",
                URLError(
                    ConnectionRefusedError(
                        111, f"Connection refused for {WEBHOOK_URL}"
                    )
                ),
            ),
            (
                "DNS lookup failed",
                URLError(
                    socket.gaierror(
                        -2, f"Name or service not known: {WEBHOOK_URL}"
                    )
                ),
            ),
        )
        for failure_name, failure in failures:
            with self.subTest(failure=failure_name):
                response = Mock()
                response.getcode.return_value = 200
                response.read.return_value = b"not_ok"
                response.__enter__ = Mock(return_value=response)
                response.__exit__ = Mock(return_value=False)
                opener = Mock()
                opener.open.side_effect = [failure, response]
                stdout = StringIO()
                stderr = StringIO()

                with patch("team_alert.build_opener", return_value=opener), patch(
                    "team_alert.time.sleep"
                ) as sleep, redirect_stdout(stdout), redirect_stderr(stderr):
                    result = self.run_send()

                self.assertEqual(result, 1)
                self.assertEqual(opener.open.call_count, 2)
                sleep.assert_called_once_with(0.25)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(
                    stderr.getvalue().strip(),
                    "The alert provider returned an unexpected "
                    "acknowledgement (HTTP 200); "
                    "webhook details were withheld.",
                )
                self.assertNotIn(
                    WEBHOOK_URL,
                    stdout.getvalue() + stderr.getvalue(),
                )

    def test_each_provider_success_acknowledgement_is_quiet(self):
        expected_responses = {
            "slack": (200, b"ok"),
            "discord": (204, b""),
            "teams": (200, b"1"),
        }
        for provider, (status, body) in expected_responses.items():
            with self.subTest(provider=provider):
                response = Mock()
                response.getcode.return_value = status
                response.read.return_value = body
                response.__enter__ = Mock(return_value=response)
                response.__exit__ = Mock(return_value=False)
                stdout = StringIO()
                stderr = StringIO()
                opener = Mock()
                opener.open.return_value = response
                with patch(
                    "team_alert.build_opener",
                    return_value=opener,
                ) as mocked_build_opener:
                    with redirect_stdout(stdout), redirect_stderr(stderr):
                        result = self.run_send(provider)

                self.assertEqual(result, 0)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(stderr.getvalue(), "")
                request = opener.open.call_args.args[0]
                self.assertEqual(request.full_url, WEBHOOK_URL)
                self.assertEqual(request.method, "POST")
                self.assertEqual(request.data, b'{"text":"test alert"}')
                self.assertEqual(opener.open.call_args.kwargs["timeout"], 20)
                self.assertIsInstance(
                    mocked_build_opener.call_args.args[0],
                    HTTPRedirectHandler,
                )
                response.read.assert_called_once_with(len(body) + 1)

    def test_unexpected_acknowledgements_are_classified_without_webhook_details(self):
        rejected_responses = (
            ("slack", 200, b"not_ok"),
            ("slack", 202, b"ok"),
            (
                "discord",
                204,
                f"private-response {WEBHOOK_URL}".encode("utf-8"),
            ),
            ("discord", 200, b'{"message":"rejected"}'),
            ("teams", 200, b"0"),
            ("teams", 202, b"1"),
        )
        for provider, status, body in rejected_responses:
            with self.subTest(provider=provider, status=status, body=body):
                response = Mock()
                response.getcode.return_value = status
                response.read.return_value = body
                response.__enter__ = Mock(return_value=response)
                response.__exit__ = Mock(return_value=False)
                stdout = StringIO()
                stderr = StringIO()
                opener = Mock()
                opener.open.return_value = response

                with patch(
                    "team_alert.build_opener",
                    return_value=opener,
                ):
                    with redirect_stdout(stdout), redirect_stderr(stderr):
                        result = self.run_send(provider)

                self.assertEqual(result, 1)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(
                    stderr.getvalue().strip(),
                    f"The alert provider returned an unexpected "
                    f"acknowledgement (HTTP {status}); "
                    "webhook details were withheld.",
                )
                self.assertNotIn(WEBHOOK_URL, stdout.getvalue() + stderr.getvalue())
                self.assertNotIn(
                    "private-response",
                    stdout.getvalue() + stderr.getvalue(),
                )
                self.assertNotIn(
                    "rejected",
                    stdout.getvalue() + stderr.getvalue(),
                )

    def test_successful_delivery_request_is_quiet(self):
        response = Mock()
        response.getcode.return_value = 200
        response.read.return_value = b"ok"
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=False)
        stdout = StringIO()
        stderr = StringIO()
        opener = Mock()
        opener.open.return_value = response
        with patch(
            "team_alert.build_opener",
            return_value=opener,
        ) as mocked_build_opener:
            with redirect_stdout(stdout), redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 0)
        self.assertEqual(stdout.getvalue(), "")
        self.assertEqual(stderr.getvalue(), "")
        request = opener.open.call_args.args[0]
        self.assertEqual(request.full_url, WEBHOOK_URL)
        self.assertEqual(request.method, "POST")
        self.assertEqual(request.data, b'{"text":"test alert"}')
        self.assertEqual(opener.open.call_args.kwargs["timeout"], 20)
        self.assertIsInstance(
            mocked_build_opener.call_args.args[0],
            HTTPRedirectHandler,
        )
        response.read.assert_called_once_with(3)

    def test_heartbeat_verification_failure_alert_is_sent(self):
        workflow_url = (
            "https://github.com/example/project/actions/workflows/"
            "check-sepolia-liquidity.yml"
        )
        payload = build_heartbeat_verification_failure_payload(
            "slack",
            workflow_url,
        )
        self.payload_path.write_text(json.dumps(payload), encoding="utf-8")
        response = Mock()
        response.getcode.return_value = 200
        response.read.return_value = b"ok"
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=False)
        opener = Mock()
        opener.open.return_value = response
        stdout = StringIO()
        stderr = StringIO()

        with patch("team_alert.build_opener", return_value=opener):
            with redirect_stdout(stdout), redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 0)
        self.assertEqual(stdout.getvalue(), "")
        self.assertEqual(stderr.getvalue(), "")
        request = opener.open.call_args.args[0]
        self.assertEqual(request.method, "POST")
        self.assertEqual(request.data, json.dumps(payload).encode("utf-8"))
        self.assertIn(workflow_url, request.data.decode("utf-8"))

    def test_github_api_recovery_alert_is_sent(self):
        watchdog_url = (
            "https://github.com/example/project/actions/workflows/"
            "watch-sepolia-monitor.yml"
        )
        payload = build_github_api_recovery_payload(
            "slack",
            watchdog_url,
        )
        self.payload_path.write_text(json.dumps(payload), encoding="utf-8")
        response = Mock()
        response.getcode.return_value = 200
        response.read.return_value = b"ok"
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=False)
        opener = Mock()
        opener.open.return_value = response
        stdout = StringIO()
        stderr = StringIO()

        with patch("team_alert.build_opener", return_value=opener):
            with redirect_stdout(stdout), redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 0)
        self.assertEqual(stdout.getvalue(), "")
        self.assertEqual(stderr.getvalue(), "")
        request = opener.open.call_args.args[0]
        self.assertEqual(request.method, "POST")
        self.assertEqual(request.data, json.dumps(payload).encode("utf-8"))
        self.assertIn(watchdog_url, request.data.decode("utf-8"))


if __name__ == "__main__":
    unittest.main()
