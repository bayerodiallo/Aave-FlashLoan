#!/usr/bin/env python3
"""Build validated Slack, Discord, and Teams webhook payloads."""

import argparse
import http.client
import html
import json
import os
import socket
import sys
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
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


class AlertConfigurationError(ValueError):
    """An alert provider or webhook setting is invalid."""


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


def deliver_webhook(webhook_url, payload_path):
    """Send a prepared alert, reporting failures without exposing endpoint details."""
    try:
        with open(payload_path, "rb") as payload_file:
            payload = payload_file.read()
        request = Request(
            webhook_url,
            data=payload,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urlopen(request, timeout=20):
            pass
    except (
        HTTPError,
        URLError,
        TimeoutError,
        socket.timeout,
        http.client.HTTPException,
        OSError,
        ValueError,
    ):
        print(DELIVERY_ERROR, file=sys.stderr)
        return False
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--kind", choices=("failure", "test"))
    mode.add_argument("--send", action="store_true")
    parser.add_argument("--output")
    parser.add_argument("--input")
    args = parser.parse_args()

    if args.send:
        if not args.input or args.output:
            parser.error("--send requires --input and cannot be combined with --output")
        try:
            validate_configuration(
                os.environ.get("TEAM_ALERT_PROVIDER"),
                os.environ.get("TEAM_ALERT_WEBHOOK_URL"),
            )
        except AlertConfigurationError as error:
            print(str(error), file=sys.stderr)
            return 2
        return 0 if deliver_webhook(
            os.environ["TEAM_ALERT_WEBHOOK_URL"],
            args.input,
        ) else 1

    if not args.output or args.input:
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
        else:
            payload = build_test_payload(
                provider,
                os.environ["WORKFLOW_RUN_URL"],
            )
        with open(args.output, "w", encoding="utf-8") as payload_file:
            json.dump(payload, payload_file)
    except AlertConfigurationError as error:
        print(str(error), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
