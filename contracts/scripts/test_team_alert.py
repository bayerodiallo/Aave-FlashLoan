import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.error import HTTPError

from team_alert import (
    AlertConfigurationError,
    build_failure_payload,
    build_test_payload,
    main,
    validate_configuration,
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

    def run_send(self):
        with patch(
            "sys.argv",
            ["team_alert.py", "--send", "--input", str(self.payload_path)],
        ):
            with patch.dict(
                os.environ,
                {
                    "TEAM_ALERT_PROVIDER": "slack",
                    "TEAM_ALERT_WEBHOOK_URL": WEBHOOK_URL,
                },
            ):
                return main()

    def test_http_error_fails_with_generic_output_and_no_webhook_url(self):
        http_error = HTTPError(
            WEBHOOK_URL,
            503,
            "Service unavailable",
            hdrs=None,
            fp=None,
        )
        stderr = StringIO()
        with patch("team_alert.urlopen", side_effect=http_error):
            with redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 1)
        self.assertEqual(stderr.getvalue().strip(), (
            "Failed to deliver the alert; webhook details were withheld."
        ))
        self.assertNotIn(WEBHOOK_URL, stderr.getvalue())

    def test_timeout_fails_with_generic_output_and_no_webhook_url(self):
        stderr = StringIO()
        with patch(
            "team_alert.urlopen",
            side_effect=TimeoutError(f"timed out connecting to {WEBHOOK_URL}"),
        ):
            with redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 1)
        self.assertEqual(stderr.getvalue().strip(), (
            "Failed to deliver the alert; webhook details were withheld."
        ))
        self.assertNotIn(WEBHOOK_URL, stderr.getvalue())

    def test_successful_delivery_is_quiet(self):
        response = Mock()
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=False)
        stdout = StringIO()
        stderr = StringIO()
        with patch("team_alert.urlopen", return_value=response) as mocked_urlopen:
            with redirect_stdout(stdout), redirect_stderr(stderr):
                result = self.run_send()

        self.assertEqual(result, 0)
        self.assertEqual(stdout.getvalue(), "")
        self.assertEqual(stderr.getvalue(), "")
        request = mocked_urlopen.call_args.args[0]
        self.assertEqual(request.full_url, WEBHOOK_URL)
        self.assertEqual(request.method, "POST")
        self.assertEqual(request.data, b'{"text":"test alert"}')
        self.assertEqual(mocked_urlopen.call_args.kwargs["timeout"], 20)
        response.read.assert_not_called()


if __name__ == "__main__":
    unittest.main()
