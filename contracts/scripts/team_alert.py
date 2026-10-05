#!/usr/bin/env python3
"""Build validated Slack, Discord, and Teams webhook payloads."""

import argparse
import csv
import http.client
import html
import json
import math
import os
import socket
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener
from urllib.parse import urlparse


SUPPORTED_PROVIDERS = {"slack", "teams", "discord"}
PROVIDER_ERROR = (
    "Set the repository variable TEAM_ALERT_PROVIDER to slack, teams, or discord."
)
WEBHOOK_ERROR = (
    "Set the repository secret TEAM_ALERT_WEBHOOK_URL to the HTTPS webhook for the team channel."
)
DELIVERY_ERROR = (
    "Failed to deliver the alert; webhook details were withheld."
)
PROVIDER_REJECTION_ERROR = "The alert provider rejected the request"
UNEXPECTED_ACKNOWLEDGEMENT_ERROR = (
    "The alert provider returned an unexpected acknowledgement"
)
DELIVERY_MAX_ATTEMPTS = 3
DELIVERY_RETRY_DELAY_SECONDS = 0.25
PROVIDER_SUCCESS_RESPONSES = {
    "slack": (200, b"ok"),
    "discord": (204, b""),
    "teams": (200, b"1"),
}
MEASUREMENT_FIELDS = (
    "block_number",
    "quote_link_per_dai",
    "quote_link_wei",
    "active_liquidity_raw",
)


class _NoRedirectHandler(HTTPRedirectHandler):
    """Reject redirects so webhook POSTs cannot be reported as delivered elsewhere."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class AlertConfigurationError(ValueError):
    """An alert provider or webhook setting is invalid."""


def _report_delivery_diagnostic(message, status_code=None):
    """Print a fixed diagnostic and only a validated numeric HTTP status."""
    status = (
        f" (HTTP {status_code})"
        if type(status_code) is int and 100 <= status_code <= 599
        else ""
    )
    print(
        f"{message}{status}; webhook details were withheld.",
        file=sys.stderr,
    )


def _reject_nonstandard_json_constant(_constant):
    """Reject JavaScript constants that Python's JSON decoder accepts by default."""
    raise ValueError("Non-standard JSON constants are not valid.")


def validate_configuration(provider_value, webhook_value):
    """Validate alert settings without returning or printing the webhook URL."""
    provider = (provider_value or "").strip().lower()
    if provider not in SUPPORTED_PROVIDERS:
        raise AlertConfigurationError(PROVIDER_ERROR)

    webhook_url = webhook_value or ""
    try:
        parsed_url = urlparse(webhook_url)
        valid_webhook = (
            parsed_url.scheme == "https"
            and bool(parsed_url.hostname)
            and parsed_url.username is None
            and parsed_url.password is None
            and webhook_url == webhook_url.strip()
            and not any(
                character.isspace() or ord(character) < 32
                for character in webhook_url
            )
        )
        # Accessing port also validates malformed port numbers.
        if parsed_url.port is not None and not 1 <= parsed_url.port <= 65535:
            valid_webhook = False
    except ValueError:
        valid_webhook = False

    if not valid_webhook:
        raise AlertConfigurationError(WEBHOOK_ERROR)
    return provider


def _teams_card(title, message, theme_color):
    return {
        "@type": "MessageCard",
        "@context": "http://schema.org/extensions",
        "summary": title,
        "themeColor": theme_color,
        "title": title,
        "text": message,
    }


def build_failure_payload(provider, workflow, ref, sha, run_url):
    text = (
        f"Sepolia liquidity check failed: {workflow} on {ref} "
        f"(commit {sha[:12]}). Run: {run_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        title = "Sepolia liquidity check failed"
        teams_text = (
            f"{html.escape(workflow)} failed on {html.escape(ref)} "
            f"(commit {html.escape(sha[:12])}). "
            f"[Open the run]({html.escape(run_url)})."
        )
        return _teams_card(title, teams_text, "D92D20")
    raise AlertConfigurationError(PROVIDER_ERROR)


def build_test_payload(provider, run_url):
    text = (
        "TEST ALERT — Sepolia liquidity monitor channel delivery check. "
        f"No Sepolia check was run. Run: {run_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        title = "TEST ALERT — Sepolia liquidity monitor"
        teams_text = (
            "TEST ALERT — This is a test of team-channel delivery. "
            "No Sepolia check was run. "
            f"[Open the workflow run]({html.escape(run_url)})."
        )
        return _teams_card(title, teams_text, "0078D4")
    raise AlertConfigurationError(PROVIDER_ERROR)


def assess_history_freshness(csv_path, max_age_hours, now=None):
    """Return the age of the latest row containing an actual observation."""
    if not math.isfinite(max_age_hours) or max_age_hours <= 0:
        raise ValueError("The measurement freshness threshold must be positive.")

    latest_measurement = None
    with Path(csv_path).open(encoding="utf-8", newline="") as history:
        reader = csv.DictReader(history)
        if not reader.fieldnames or "recorded_at_utc" not in reader.fieldnames:
            raise ValueError("The monitoring CSV is missing recorded_at_utc.")

        for row in reader:
            has_measurement = (
                (row.get("quote_status") or "").strip().lower() == "measured"
                or any(
                    (row.get(field) or "").strip()
                    for field in MEASUREMENT_FIELDS
                )
            )
            if not has_measurement:
                continue
            recorded_at = row.get("recorded_at_utc")
            if not isinstance(recorded_at, str) or not recorded_at.strip():
                raise ValueError(
                    "The monitoring CSV contains an invalid measurement timestamp."
                )
            try:
                measurement_time = datetime.fromisoformat(
                    recorded_at.strip().replace("Z", "+00:00")
                )
            except ValueError as error:
                raise ValueError(
                    "The monitoring CSV contains an invalid measurement timestamp."
                ) from error
            if measurement_time.tzinfo is None:
                raise ValueError(
                    "The monitoring CSV contains a measurement timestamp without a timezone."
                )
            measurement_time = measurement_time.astimezone(timezone.utc)
            if latest_measurement is None or measurement_time > latest_measurement:
                latest_measurement = measurement_time

    if latest_measurement is None:
        return {
            "stale": False,
            "latest_measurement_at": "",
            "measurement_age_hours": "",
        }

    current_time = now or datetime.now(timezone.utc)
    if current_time.tzinfo is None:
        raise ValueError("The current time must include a timezone.")
    age_seconds = max(
        0.0,
        (current_time.astimezone(timezone.utc) - latest_measurement).total_seconds(),
    )
    age_hours = age_seconds / 3600
    return {
        "stale": age_hours > max_age_hours,
        "latest_measurement_at": latest_measurement.isoformat().replace(
            "+00:00", "Z"
        ),
        "measurement_age_hours": f"{age_hours:.2f}",
    }


def _read_alert_state(state_path):
    path = Path(state_path)
    if not path.exists():
        return False

    try:
        with path.open(encoding="utf-8") as state_file:
            state = json.load(state_file)
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError("The saved measurement alert state is invalid.") from error

    if (
        not isinstance(state, dict)
        or set(state) != {"schema_version", "stale"}
        or type(state["schema_version"]) is not int
        or state["schema_version"] != 1
        or type(state["stale"]) is not bool
    ):
        raise ValueError("The saved measurement alert state is invalid.")
    return state["stale"]


def _write_alert_state(state_path, stale):
    path = Path(state_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary_path = path.with_name(f".{path.name}.tmp")
    with temporary_path.open("w", encoding="utf-8") as state_file:
        json.dump({"schema_version": 1, "stale": stale}, state_file)
        state_file.write("\n")
    temporary_path.replace(path)


def assess_alert_transition(csv_path, max_age_hours, state_path, now=None):
    """Assess history and persist whether the monitor is in a stale period."""
    freshness = assess_history_freshness(csv_path, max_age_hours, now=now)
    was_stale = _read_alert_state(state_path)
    has_measurement = bool(freshness["latest_measurement_at"])
    is_stale = freshness["stale"] if has_measurement else was_stale
    freshness["stale"] = is_stale
    freshness["stale_alert_due"] = is_stale and not was_stale
    freshness["recovered"] = was_stale and has_measurement and not is_stale
    _write_alert_state(state_path, is_stale)
    return freshness


def write_freshness_outputs(output_path, freshness):
    """Write sanitized freshness details to a GitHub Actions output file."""
    with open(output_path, "a", encoding="utf-8") as output_file:
        output_file.write(f"measurements_stale={str(freshness['stale']).lower()}\n")
        output_file.write(
            f"stale_alert_due={str(freshness['stale_alert_due']).lower()}\n"
        )
        output_file.write(
            f"measurements_recovered={str(freshness['recovered']).lower()}\n"
        )
        output_file.write(
            f"latest_measurement_at={freshness['latest_measurement_at']}\n"
        )
        output_file.write(
            f"measurement_age_hours={freshness['measurement_age_hours']}\n"
        )


def _read_heartbeat_alert_state(state_path):
    path = Path(state_path)
    if not path.exists():
        return {
            "missing_heartbeat": False,
            "github_api_verification_failed": False,
        }

    try:
        with path.open(encoding="utf-8") as state_file:
            state = json.load(state_file)
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError("The saved heartbeat alert state is invalid.") from error

    if not isinstance(state, dict):
        raise ValueError("The saved heartbeat alert state is invalid.")
    legacy_keys = {"schema_version", "missing_heartbeat"}
    current_keys = legacy_keys | {"github_api_verification_failed"}
    if (
        set(state) not in (legacy_keys, current_keys)
        or type(state["schema_version"]) is not int
        or state["schema_version"] != 1
        or type(state["missing_heartbeat"]) is not bool
        or (
            "github_api_verification_failed" in state
            and type(state["github_api_verification_failed"]) is not bool
        )
    ):
        raise ValueError("The saved heartbeat alert state is invalid.")
    return {
        "missing_heartbeat": state["missing_heartbeat"],
        "github_api_verification_failed": state.get(
            "github_api_verification_failed", False
        ),
    }


def _write_heartbeat_alert_state(
    state_path, missing, github_api_verification_failed
):
    path = Path(state_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary_path = path.with_name(f".{path.name}.tmp")
    with temporary_path.open("w", encoding="utf-8") as state_file:
        json.dump(
            {
                "schema_version": 1,
                "missing_heartbeat": missing,
                "github_api_verification_failed": (
                    github_api_verification_failed
                ),
            },
            state_file,
        )
        state_file.write("\n")
    temporary_path.replace(path)


def assess_heartbeat_alert_transition(missing, state_path):
    """Persist heartbeat status and report new outage or recovery transitions."""
    if type(missing) is not bool:
        raise ValueError("The heartbeat status must be a boolean.")
    saved_state = _read_heartbeat_alert_state(state_path)
    was_missing = saved_state["missing_heartbeat"]
    transition = {
        "missing_heartbeat": missing,
        "heartbeat_alert_due": missing and not was_missing,
        "heartbeat_recovered": was_missing and not missing,
    }
    _write_heartbeat_alert_state(
        state_path,
        missing,
        saved_state["github_api_verification_failed"],
    )
    return transition


def assess_github_api_verification_transition(
    verification_failed, state_path
):
    """Persist GitHub API status and report an outage-to-recovery transition."""
    if type(verification_failed) is not bool:
        raise ValueError("The GitHub API verification status must be a boolean.")
    saved_state = _read_heartbeat_alert_state(state_path)
    transition = {
        "github_api_verification_failed": verification_failed,
        "github_api_recovered": (
            saved_state["github_api_verification_failed"]
            and not verification_failed
        ),
    }
    _write_heartbeat_alert_state(
        state_path,
        saved_state["missing_heartbeat"],
        verification_failed,
    )
    return transition


def write_heartbeat_outputs(output_path, transition):
    """Write heartbeat transition flags to a GitHub Actions output file."""
    with open(output_path, "a", encoding="utf-8") as output_file:
        output_file.write(
            "heartbeat_alert_due="
            f"{str(transition['heartbeat_alert_due']).lower()}\n"
        )
        output_file.write(
            "heartbeat_recovered="
            f"{str(transition['heartbeat_recovered']).lower()}\n"
        )


def write_github_api_outputs(output_path, transition):
    """Write GitHub API verification transition flags to Actions outputs."""
    with open(output_path, "a", encoding="utf-8") as output_file:
        output_file.write(
            "github_api_recovered="
            f"{str(transition['github_api_recovered']).lower()}\n"
        )


def build_stale_payload(
    provider, last_measurement_at, age_hours, max_age_hours, run_url
):
    text = (
        "Sepolia liquidity monitoring is stale: the last measurement was "
        f"{last_measurement_at} ({age_hours} hours ago; freshness limit "
        f"{max_age_hours} hours). Check the scheduled workflow and Sepolia RPC "
        f"configuration. Run: {run_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        teams_text = (
            "Sepolia liquidity monitoring is stale. "
            f"Last measured at {html.escape(last_measurement_at)} "
            f"({html.escape(age_hours)} hours ago; freshness limit "
            f"{html.escape(max_age_hours)} hours). Check the scheduled workflow "
            "and Sepolia RPC configuration. "
            f"[Open the run]({html.escape(run_url)})."
        )
        return _teams_card(
            "Sepolia liquidity monitoring is stale",
            teams_text,
            "EAAA08",
        )
    raise AlertConfigurationError(PROVIDER_ERROR)


def build_missing_heartbeat_payload(
    provider,
    last_successful_run_at,
    age_hours,
    max_age_hours,
    workflow_url,
):
    if last_successful_run_at:
        heartbeat_status = (
            f"The last successful scheduled run was {last_successful_run_at} "
            f"({age_hours} hours ago; limit {max_age_hours} hours)."
        )
    else:
        heartbeat_status = "No successful scheduled run has been recorded."

    text = (
        "Sepolia scheduled monitor heartbeat is missing. "
        f"{heartbeat_status} Check why scheduled runs are not starting or "
        f"succeeding. Open the affected workflow: {workflow_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        if last_successful_run_at:
            teams_status = (
                f"The last successful scheduled run was "
                f"{html.escape(last_successful_run_at)} "
                f"({html.escape(age_hours)} hours ago; limit "
                f"{html.escape(max_age_hours)} hours)."
            )
        else:
            teams_status = "No successful scheduled run has been recorded."
        teams_text = (
            "Sepolia scheduled monitor heartbeat is missing. "
            f"{teams_status} Check why scheduled runs are not starting or "
            f"succeeding. [Open the affected workflow]"
            f"({html.escape(workflow_url, quote=True)})."
        )
        return _teams_card(
            "Sepolia scheduled monitor heartbeat missing",
            teams_text,
            "EAAA08",
        )
    raise AlertConfigurationError(PROVIDER_ERROR)


def build_heartbeat_verification_failure_payload(provider, workflow_url):
    text = (
        "Sepolia scheduled monitor heartbeat could not be verified: the "
        "watchdog could not query GitHub Actions for the latest successful "
        "scheduled run. This does not confirm that the heartbeat is missing. "
        "Check GitHub API availability and watchdog permissions. "
        f"Open the affected workflow: {workflow_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        teams_text = (
            "Sepolia scheduled monitor heartbeat could not be verified: the "
            "watchdog could not query GitHub Actions for the latest successful "
            "scheduled run. This does not confirm that the heartbeat is "
            "missing. Check GitHub API availability and watchdog permissions. "
            f"[Open the affected workflow]"
            f"({html.escape(workflow_url, quote=True)})."
        )
        return _teams_card(
            "Sepolia monitor heartbeat could not be verified",
            teams_text,
            "EAAA08",
        )
    raise AlertConfigurationError(PROVIDER_ERROR)


def build_heartbeat_recovery_payload(
    provider, last_successful_run_at, workflow_url
):
    text = (
        "Sepolia scheduled monitor heartbeat has recovered: the latest "
        f"successful scheduled run was {last_successful_run_at}. "
        f"Open the affected workflow: {workflow_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        teams_text = (
            "Sepolia scheduled monitor heartbeat has recovered: the latest "
            f"successful scheduled run was "
            f"{html.escape(last_successful_run_at)}. "
            f"[Open the affected workflow]"
            f"({html.escape(workflow_url, quote=True)})."
        )
        return _teams_card(
            "Sepolia scheduled monitor heartbeat recovered",
            teams_text,
            "2E8540",
        )
    raise AlertConfigurationError(PROVIDER_ERROR)


def build_github_api_recovery_payload(provider, workflow_url):
    text = (
        "GitHub API access has recovered: the Sepolia watchdog can now query "
        "GitHub Actions again. This is separate from the monitor heartbeat "
        f"status. Open the watchdog workflow: {workflow_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        teams_text = (
            "GitHub API access has recovered: the Sepolia watchdog can now "
            "query GitHub Actions again. This is separate from the monitor "
            "heartbeat status. "
            f"[Open the watchdog workflow]"
            f"({html.escape(workflow_url, quote=True)})."
        )
        return _teams_card(
            "GitHub API access recovered",
            teams_text,
            "2E8540",
        )
    raise AlertConfigurationError(PROVIDER_ERROR)


def build_recovery_payload(provider, measurement_at, run_url):
    text = (
        "Sepolia liquidity monitoring has recovered: a fresh measurement was "
        f"recorded at {measurement_at}. Run: {run_url}"
    )
    if provider == "slack":
        return {"text": text}
    if provider == "discord":
        return {"content": text}
    if provider == "teams":
        teams_text = (
            "Sepolia liquidity monitoring has recovered: a fresh measurement "
            f"was recorded at {html.escape(measurement_at)}. "
            f"[Open the run]({html.escape(run_url)})."
        )
        return _teams_card(
            "Sepolia liquidity monitoring recovered",
            teams_text,
            "12B76A",
        )
    raise AlertConfigurationError(PROVIDER_ERROR)


def deliver_webhook(provider, webhook_url, payload_path):
    """Send a prepared alert, reporting failures without exposing endpoint details."""
    try:
        with open(payload_path, "rb") as payload_file:
            payload = payload_file.read()
        json.loads(payload, parse_constant=_reject_nonstandard_json_constant)
        request = Request(
            webhook_url,
            data=payload,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        opener = build_opener(_NoRedirectHandler())
    except (
        HTTPError,
        URLError,
        TimeoutError,
        socket.timeout,
        http.client.HTTPException,
        OSError,
        ValueError,
        RecursionError,
    ):
        print(DELIVERY_ERROR, file=sys.stderr)
        return False

    for attempt in range(DELIVERY_MAX_ATTEMPTS):
        try:
            response = opener.open(request, timeout=20)
        except HTTPError as error:
            _report_delivery_diagnostic(
                PROVIDER_REJECTION_ERROR,
                error.code,
            )
            return False
        except (
            URLError,
            TimeoutError,
            socket.timeout,
            http.client.HTTPException,
            OSError,
            ValueError,
        ) as error:
            reason = error.reason if isinstance(error, URLError) else error
            retryable_before_delivery = (
                not isinstance(error, HTTPError)
                and isinstance(reason, (socket.gaierror, ConnectionRefusedError))
            )
            if retryable_before_delivery and attempt + 1 < DELIVERY_MAX_ATTEMPTS:
                time.sleep(DELIVERY_RETRY_DELAY_SECONDS * (attempt + 1))
                continue
            print(DELIVERY_ERROR, file=sys.stderr)
            return False

        status_code = None
        acknowledgement_matches = False
        try:
            with response:
                expected_status, expected_body = PROVIDER_SUCCESS_RESPONSES[provider]
                status_code = response.getcode()
                if status_code == expected_status:
                    acknowledgement_matches = (
                        response.read(len(expected_body) + 1) == expected_body
                    )
        except HTTPError as error:
            _report_delivery_diagnostic(
                PROVIDER_REJECTION_ERROR,
                error.code,
            )
            return False
        except (
            URLError,
            TimeoutError,
            socket.timeout,
            http.client.HTTPException,
            OSError,
            ValueError,
        ):
            print(DELIVERY_ERROR, file=sys.stderr)
            return False
        if not acknowledgement_matches:
            _report_delivery_diagnostic(
                UNEXPECTED_ACKNOWLEDGEMENT_ERROR,
                status_code,
            )
            return False
        return True

    print(DELIVERY_ERROR, file=sys.stderr)
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument(
        "--kind",
        choices=(
            "failure",
            "test",
            "stale",
            "recovery",
            "freshness",
            "missing-heartbeat",
            "heartbeat-recovery",
            "heartbeat-verification-failure",
            "github-api-recovery",
            "github-api-verification",
            "heartbeat",
        ),
    )
    mode.add_argument("--send", action="store_true")
    parser.add_argument("--output")
    parser.add_argument("--input")
    parser.add_argument("--csv", type=Path)
    parser.add_argument("--state", type=Path)
    parser.add_argument("--max-age-hours", type=float)
    parser.add_argument("--github-output")
    parser.add_argument("--missing", choices=("true", "false"))
    parser.add_argument("--verification-failed", choices=("true", "false"))
    args = parser.parse_args()

    if args.kind == "github-api-verification":
        if (
            args.output
            or args.input
            or args.csv
            or args.state is None
            or args.max_age_hours is not None
            or not args.github_output
            or args.missing is not None
            or args.verification_failed is None
        ):
            parser.error(
                "--kind github-api-verification requires "
                "--verification-failed, --state, and --github-output"
            )
        try:
            transition = assess_github_api_verification_transition(
                args.verification_failed == "true",
                args.state,
            )
            write_github_api_outputs(args.github_output, transition)
        except (OSError, ValueError) as error:
            print(
                f"Could not assess GitHub API verification state: {error}",
                file=sys.stderr,
            )
            return 2
        return 0

    if args.kind == "heartbeat":
        if (
            args.output
            or args.input
            or args.csv
            or args.state is None
            or args.max_age_hours is not None
            or not args.github_output
            or args.missing is None
            or args.verification_failed is not None
        ):
            parser.error(
                "--kind heartbeat requires --missing, --state, and "
                "--github-output"
            )
        try:
            transition = assess_heartbeat_alert_transition(
                args.missing == "true",
                args.state,
            )
            write_heartbeat_outputs(args.github_output, transition)
        except (OSError, ValueError) as error:
            print(
                f"Could not assess Sepolia heartbeat alert state: {error}",
                file=sys.stderr,
            )
            return 2
        return 0

    if args.kind == "freshness":
        if (
            args.output
            or args.input
            or not args.csv
            or not args.state
            or args.max_age_hours is None
            or not args.github_output
            or args.verification_failed is not None
        ):
            parser.error(
                "--kind freshness requires --csv, --state, --max-age-hours, "
                "and --github-output"
            )
        try:
            freshness = assess_alert_transition(
                args.csv,
                args.max_age_hours,
                args.state,
            )
            write_freshness_outputs(args.github_output, freshness)
        except (OSError, ValueError, csv.Error) as error:
            print(f"Could not assess Sepolia measurement freshness: {error}", file=sys.stderr)
            return 2
        return 0

    if args.send:
        if (
            not args.input
            or args.output
            or args.csv
            or args.state
            or args.max_age_hours is not None
            or args.github_output
            or args.missing
            or args.verification_failed is not None
        ):
            parser.error("--send requires --input and cannot be combined with --output")
        try:
            provider = validate_configuration(
                os.environ.get("TEAM_ALERT_PROVIDER"),
                os.environ.get("TEAM_ALERT_WEBHOOK_URL"),
            )
        except AlertConfigurationError as error:
            print(str(error), file=sys.stderr)
            return 2
        return 0 if deliver_webhook(
            provider,
            os.environ["TEAM_ALERT_WEBHOOK_URL"],
            args.input,
        ) else 1

    if (
        not args.output
        or args.input
        or args.csv
        or args.state
        or args.github_output
        or args.max_age_hours is not None
        or args.missing
        or args.verification_failed is not None
    ):
        parser.error("--kind requires --output and cannot be combined with --input")

    try:
        provider = validate_configuration(
            os.environ.get("TEAM_ALERT_PROVIDER"),
            os.environ.get("TEAM_ALERT_WEBHOOK_URL"),
        )
        if args.kind == "failure":
            payload = build_failure_payload(
                provider,
                os.environ["WORKFLOW_NAME"],
                os.environ["WORKFLOW_REF"],
                os.environ["WORKFLOW_SHA"],
                os.environ["WORKFLOW_RUN_URL"],
            )
        elif args.kind == "test":
            payload = build_test_payload(
                provider,
                os.environ["WORKFLOW_RUN_URL"],
            )
        elif args.kind == "recovery":
            payload = build_recovery_payload(
                provider,
                os.environ["LAST_MEASUREMENT_AT"],
                os.environ["WORKFLOW_RUN_URL"],
            )
        elif args.kind == "heartbeat-recovery":
            payload = build_heartbeat_recovery_payload(
                provider,
                os.environ["LAST_SUCCESSFUL_RUN_AT"],
                os.environ["MONITORED_WORKFLOW_URL"],
            )
        elif args.kind == "github-api-recovery":
            payload = build_github_api_recovery_payload(
                provider,
                os.environ["WATCHDOG_WORKFLOW_URL"],
            )
        elif args.kind == "heartbeat-verification-failure":
            payload = build_heartbeat_verification_failure_payload(
                provider,
                os.environ["MONITORED_WORKFLOW_URL"],
            )
        elif args.kind == "missing-heartbeat":
            payload = build_missing_heartbeat_payload(
                provider,
                os.environ["LAST_SUCCESSFUL_RUN_AT"],
                os.environ["SUCCESSFUL_RUN_AGE_HOURS"],
                os.environ["SEPOLIA_MONITOR_MAX_AGE_HOURS"],
                os.environ["MONITORED_WORKFLOW_URL"],
            )
        else:
            age_hours = os.environ["MEASUREMENT_AGE_HOURS"]
            max_age_hours = os.environ["SEPOLIA_LIQUIDITY_MAX_AGE_HOURS"]
            payload = build_stale_payload(
                provider,
                os.environ["LAST_MEASUREMENT_AT"],
                age_hours,
                max_age_hours,
                os.environ["WORKFLOW_RUN_URL"],
            )
        with open(args.output, "w", encoding="utf-8") as payload_file:
            json.dump(payload, payload_file)
    except KeyError:
        print(
            "Missing workflow metadata required to build the alert.",
            file=sys.stderr,
        )
        return 2
    except AlertConfigurationError as error:
        print(str(error), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
