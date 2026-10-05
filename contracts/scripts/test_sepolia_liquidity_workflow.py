import ast
import csv
import gzip
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from datetime import datetime, timezone
from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = (
    REPOSITORY_ROOT / ".github" / "workflows" / "check-sepolia-liquidity.yml"
)
WATCHDOG_WORKFLOW_PATH = (
    REPOSITORY_ROOT / ".github" / "workflows" / "watch-sepolia-monitor.yml"
)
HISTORY_FIELDS = [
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


def extract_job(workflow, job_name):
    match = re.search(
        rf"(?ms)^  {re.escape(job_name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)",
        workflow,
    )
    if not match:
        raise AssertionError(f"Workflow is missing the {job_name!r} job")
    return match.group(1)


def job_condition(job):
    match = re.search(r"(?m)^    if:\s*(.*?)\s*$", job)
    if not match:
        raise AssertionError("Workflow job is missing its event condition")

    condition = match.group(1)
    if condition.startswith("${{") and condition.endswith("}}"):
        condition = condition[3:-2].strip()
    return condition


def concurrency_group(workflow):
    match = re.search(r"(?m)^  group:\s*(.*?)\s*$", workflow)
    if not match:
        raise AssertionError("Workflow is missing its concurrency group")

    group = match.group(1)
    if group.startswith("${{") and group.endswith("}}"):
        group = group[3:-2].strip()
    return group


def workflow_step_script(workflow, step_name):
    step_header = f"      - name: {step_name}\n"
    step_start = workflow.index(step_header) + len(step_header)
    step_end = workflow.find("\n      - name:", step_start)
    if step_end < 0:
        step_end = len(workflow)
    step = workflow[step_start:step_end]
    run_header = "        run: |\n"
    run_start = step.find(run_header)
    if run_start < 0:
        raise AssertionError(f"Workflow step {step_name!r} has no run script")
    script_start = run_start + len(run_header)
    script_lines = []
    for line in step[script_start:].splitlines():
        if line and not line.startswith("          "):
            break
        script_lines.append(line[10:] if line else "")
    return "\n".join(script_lines) + "\n"


def evaluate_condition(
    condition,
    *,
    event_name,
    ref,
    test_alert,
    check_result,
    measurements_stale="false",
    stale_alert_due="false",
    measurements_recovered="false",
    alert_state_saved="true",
):
    """Evaluate the small GitHub Actions expression subset used by this workflow."""
    expression = condition.replace("&&", " and ").replace("||", " or ")
    expression = re.sub(r"\btrue\b", "True", expression)
    expression = re.sub(r"\bfalse\b", "False", expression)
    tree = ast.parse(expression, mode="eval")
    context = {
        "github": {"event_name": event_name, "ref": ref},
        "inputs": {"test_alert": test_alert},
        "needs": {
            "check": {
                "result": check_result,
                "outputs": {
                    "measurements_stale": measurements_stale.title(),
                    "stale_alert_due": stale_alert_due.title(),
                    "measurements_recovered": measurements_recovered.title(),
                    "alert_state_saved": alert_state_saved.title(),
                },
            }
        },
    }

    def evaluate(node):
        if isinstance(node, ast.Expression):
            return evaluate(node.body)
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.Name):
            if node.id in context:
                return context[node.id]
            raise AssertionError(f"Unsupported condition name: {node.id}")
        if isinstance(node, ast.Attribute):
            parent = evaluate(node.value)
            if not isinstance(parent, dict) or node.attr not in parent:
                raise AssertionError(f"Unsupported condition attribute: {node.attr}")
            return parent[node.attr]
        if isinstance(node, ast.BoolOp):
            values = [evaluate(value) for value in node.values]
            if isinstance(node.op, ast.And):
                return all(values)
            if isinstance(node.op, ast.Or):
                return any(values)
        if isinstance(node, ast.Compare) and len(node.ops) == 1:
            left = evaluate(node.left)
            right = evaluate(node.comparators[0])
            if isinstance(node.ops[0], ast.Eq):
                return left == right
            if isinstance(node.ops[0], ast.NotEq):
                return left != right
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Name)
            and node.func.id == "always"
            and not node.args
            and not node.keywords
        ):
            return True
        raise AssertionError(
            f"Unsupported syntax in workflow condition: {ast.dump(node)}"
        )

    return bool(evaluate(tree))


def evaluate_concurrency_group(expression, *, event_name, test_alert):
    """Evaluate the value-preserving boolean expression used for concurrency."""
    expression = expression.replace("&&", " and ").replace("||", " or ")
    expression = re.sub(r"\btrue\b", "True", expression)
    expression = re.sub(r"\bfalse\b", "False", expression)
    tree = ast.parse(expression, mode="eval")
    context = {
        "github": {"event_name": event_name},
        "inputs": {"test_alert": test_alert},
    }

    def evaluate(node):
        if isinstance(node, ast.Expression):
            return evaluate(node.body)
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.Name):
            if node.id in context:
                return context[node.id]
            raise AssertionError(f"Unsupported concurrency name: {node.id}")
        if isinstance(node, ast.Attribute):
            parent = evaluate(node.value)
            if not isinstance(parent, dict) or node.attr not in parent:
                raise AssertionError(f"Unsupported concurrency attribute: {node.attr}")
            return parent[node.attr]
        if isinstance(node, ast.BoolOp):
            values = [evaluate(value) for value in node.values]
            if isinstance(node.op, ast.And):
                return next((value for value in values if not value), values[-1])
            if isinstance(node.op, ast.Or):
                return next((value for value in values if value), values[-1])
        if isinstance(node, ast.Compare) and len(node.ops) == 1:
            left = evaluate(node.left)
            right = evaluate(node.comparators[0])
            if isinstance(node.ops[0], ast.Eq):
                return left == right
            if isinstance(node.ops[0], ast.NotEq):
                return left != right
        raise AssertionError(
            f"Unsupported syntax in concurrency expression: {ast.dump(node)}"
        )

    return evaluate(tree)


class SepoliaLiquidityWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        cls.concurrency_group = concurrency_group(cls.workflow)
        cls.check_job = extract_job(cls.workflow, "check")
        cls.failure_job = extract_job(cls.workflow, "notify-failure")
        cls.stale_job = extract_job(cls.workflow, "notify-stale")
        cls.recovered_job = extract_job(cls.workflow, "notify-recovered")
        cls.test_job = extract_job(cls.workflow, "notify-test")
        cls.check_condition = job_condition(cls.check_job)
        cls.failure_condition = job_condition(cls.failure_job)
        cls.stale_condition = job_condition(cls.stale_job)
        cls.recovered_condition = job_condition(cls.recovered_job)
        cls.test_condition = job_condition(cls.test_job)

    def test_independent_watchdog_checks_recent_success_and_alerts_with_workflow_link(
        self,
    ):
        watchdog = WATCHDOG_WORKFLOW_PATH.read_text(encoding="utf-8")

        self.assertIn('cron: "17 * * * *"', watchdog)
        self.assertNotIn('cron: "17 * * * *"', self.workflow)
        self.assertIn('cron: "0 */6 * * *"', self.workflow)
        self.assertIn("actions: read", watchdog)
        self.assertIn("contents: write", watchdog)
        self.assertIn("concurrency:", watchdog)
        self.assertIn("group: sepolia-monitor-heartbeat-watchdog", watchdog)
        self.assertIn("cancel-in-progress: false", watchdog)
        self.assertNotIn("actions/artifacts", watchdog)
        self.assertNotIn("actions/download-artifact", watchdog)
        self.assertNotIn("actions/upload-artifact", watchdog)
        self.assertNotIn("retention-days:", watchdog)
        self.assertIn("sepolia-heartbeat-state", watchdog)
        self.assertIn("git ls-remote", watchdog)
        self.assertIn("git fetch --no-tags origin", watchdog)
        self.assertIn("git show", watchdog)
        self.assertIn("git switch --orphan", watchdog)
        self.assertIn("--force-with-lease=", watchdog)
        self.assertIn("if: success()", watchdog)
        self.assertIn("event=schedule", watchdog)
        self.assertIn("status=success", watchdog)
        self.assertIn("branch=main", watchdog)
        self.assertIn("per_page=1", watchdog)
        self.assertIn('MAX_AGE_HOURS: "8"', watchdog)
        self.assertIn("workflow_runs[0].updated_at", watchdog)
        self.assertIn("if last_success=\"$(gh api", watchdog)
        self.assertIn('echo "verification_failed=true" >> "$GITHUB_OUTPUT"', watchdog)
        self.assertIn(
            "steps.heartbeat.outputs.verification_failed != 'true'",
            watchdog,
        )
        self.assertIn(
            "steps.heartbeat.outputs.verification_failed == 'true'",
            watchdog,
        )
        self.assertIn("--kind heartbeat-verification-failure", watchdog)
        self.assertIn(
            "Send the heartbeat-verification failure alert",
            watchdog,
        )
        self.assertIn("--kind github-api-verification", watchdog)
        self.assertIn("--verification-failed", watchdog)
        self.assertIn("id: api_transition", watchdog)
        self.assertIn(
            "steps.api_transition.outputs.github_api_recovered == 'true'",
            watchdog,
        )
        self.assertIn("--kind github-api-recovery", watchdog)
        self.assertIn("sepolia-github-api-recovered-alert.json", watchdog)
        self.assertIn("WATCHDOG_WORKFLOW_URL:", watchdog)
        github_api_send = workflow_step_script(
            watchdog,
            "Send the GitHub API recovery alert",
        )
        github_api_send_start = watchdog.index(
            "      - name: Send the GitHub API recovery alert"
        )
        github_api_send_end = watchdog.find("\n      - name:", github_api_send_start)
        self.assertIn(
            "TEAM_ALERT_PROVIDER: ${{ vars.TEAM_ALERT_PROVIDER }}",
            watchdog[github_api_send_start:github_api_send_end],
        )
        self.assertIn("--send", github_api_send)
        api_transition_position = watchdog.index(
            "      - name: Assess GitHub API verification transition"
        )
        heartbeat_transition_position = watchdog.index(
            "      - name: Assess heartbeat alert transition"
        )
        self.assertLess(api_transition_position, heartbeat_transition_position)
        verification_send = workflow_step_script(
            watchdog,
            "Send the heartbeat-verification failure alert",
        )
        self.assertIn(
            "steps.heartbeat.outputs.verification_failed == 'true'",
            watchdog,
        )
        self.assertIn("--send", verification_send)
        self.assertIn(
            "sepolia-heartbeat-verification-failure-alert.json",
            verification_send,
        )
        self.assertIn(
            "sepolia-heartbeat-verification-failure-alert.json",
            watchdog,
        )
        self.assertIn(
            "HEARTBEAT_MISSING: ${{ steps.heartbeat.outputs.missing }}",
            watchdog,
        )
        self.assertIn("--kind heartbeat", watchdog)
        self.assertIn("--kind missing-heartbeat", watchdog)
        self.assertIn("--kind heartbeat-recovery", watchdog)
        self.assertIn(
            "steps.transition.outputs.heartbeat_alert_due == 'true'",
            watchdog,
        )
        self.assertIn(
            "steps.transition.outputs.heartbeat_recovered == 'true'",
            watchdog,
        )
        self.assertIn("--send", watchdog)
        self.assertIn(
            "/actions/workflows/check-sepolia-liquidity.yml",
            watchdog,
        )
        state_save_position = watchdog.index(
            "      - name: Save heartbeat alert state for the next check"
        )
        for send_step in (
            "Send the heartbeat-verification failure alert",
            "Send the GitHub API recovery alert",
            "Send the missing-heartbeat alert",
            "Send the heartbeat-recovered alert",
        ):
            self.assertLess(watchdog.index(f"name: {send_step}"), state_save_position)
        self.assertIn(
            "if: success()",
            watchdog[state_save_position:],
        )
        save_script = workflow_step_script(
            watchdog,
            "Save heartbeat alert state for the next check",
        )
        self.assertIn('if [ "$current_base" != "$expected_base" ]; then', save_script)
        self.assertIn("refusing to overwrite it", save_script)
        self.assertIn("git diff --cached --quiet", save_script)
        self.assertIn("git push", save_script)

    def _run_git(self, cwd, *args, check=True):
        return subprocess.run(
            ["git", *args],
            cwd=cwd,
            text=True,
            capture_output=True,
            check=check,
        )

    def _make_heartbeat_state_repository(self, root, missing_heartbeat):
        remote = root / "heartbeat-state.git"
        checkout = root / "checkout"
        remote.mkdir()
        checkout.mkdir()
        self._run_git(remote, "init", "--bare")
        self._run_git(checkout, "init", "-b", "main")
        self._run_git(checkout, "remote", "add", "origin", str(remote))
        (checkout / "README.md").write_text("test\n", encoding="utf-8")
        self._run_git(checkout, "add", "README.md")
        self._run_git(
            checkout,
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.com",
            "commit",
            "-m",
            "initial commit",
        )
        self._run_git(
            checkout,
            "push",
            "--set-upstream",
            "origin",
            "main",
        )

        if missing_heartbeat is not None:
            state_file = "sepolia-heartbeat-alert-state.json"
            state_path = checkout / state_file
            self._run_git(
                checkout,
                "switch",
                "--orphan",
                "sepolia-heartbeat-state",
            )
            state_path.write_text(
                json.dumps(
                    {
                        "schema_version": 1,
                        "missing_heartbeat": missing_heartbeat,
                    }
                )
                + "\n",
                encoding="utf-8",
            )
            self._run_git(checkout, "add", state_file)
            self._run_git(
                checkout,
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.com",
                "commit",
                "-m",
                "initial heartbeat state",
            )
            self._run_git(
                checkout,
                "push",
                "origin",
                "HEAD:refs/heads/sepolia-heartbeat-state",
            )
            self._run_git(checkout, "switch", "main")
        return remote, checkout

    def _run_heartbeat_workflow_step(
        self,
        script,
        checkout,
        runner_temp,
        *,
        check=True,
    ):
        environment = os.environ.copy()
        environment.update(
            {
                "RUNNER_TEMP": str(runner_temp),
                "STATE_BRANCH": "sepolia-heartbeat-state",
            }
        )
        return subprocess.run(
            ["bash", "-c", script],
            cwd=checkout,
            env=environment,
            text=True,
            capture_output=True,
            check=check,
        )

    def _assess_heartbeat(self, state_path, output_path, missing):
        return subprocess.run(
            [
                sys.executable,
                str(REPOSITORY_ROOT / "contracts" / "scripts" / "team_alert.py"),
                "--kind",
                "heartbeat",
                "--missing",
                str(missing).lower(),
                "--state",
                str(state_path),
                "--github-output",
                str(output_path),
            ],
            cwd=REPOSITORY_ROOT,
            text=True,
            capture_output=True,
            check=True,
        )

    def _assess_github_api_verification(
        self, state_path, output_path, verification_failed
    ):
        return subprocess.run(
            [
                sys.executable,
                str(REPOSITORY_ROOT / "contracts" / "scripts" / "team_alert.py"),
                "--kind",
                "github-api-verification",
                "--verification-failed",
                str(verification_failed).lower(),
                "--state",
                str(state_path),
                "--github-output",
                str(output_path),
            ],
            cwd=REPOSITORY_ROOT,
            text=True,
            capture_output=True,
            check=True,
        )

    def test_heartbeat_state_survives_a_later_run_and_recovery(self):
        watchdog = WATCHDOG_WORKFLOW_PATH.read_text(encoding="utf-8")
        load_script = workflow_step_script(
            watchdog,
            "Load heartbeat alert state from its durable branch",
        )
        save_script = workflow_step_script(
            watchdog,
            "Save heartbeat alert state for the next check",
        )

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            remote, checkout = self._make_heartbeat_state_repository(root, True)
            runner_temp = root / "runner-temp"
            runner_temp.mkdir()
            state_path = runner_temp / "sepolia-heartbeat-alert-state.json"
            base_path = runner_temp / "sepolia-heartbeat-alert-state.base"
            output_path = runner_temp / "github-output.txt"

            self._run_heartbeat_workflow_step(
                load_script, checkout, runner_temp
            )
            self.assertTrue(
                json.loads(state_path.read_text(encoding="utf-8"))[
                    "missing_heartbeat"
                ]
            )
            self.assertTrue(base_path.read_text(encoding="utf-8").strip())

            self._assess_heartbeat(state_path, output_path, True)
            self.assertIn(
                "heartbeat_alert_due=false",
                output_path.read_text(encoding="utf-8"),
            )
            output_path.write_text("", encoding="utf-8")
            self._assess_heartbeat(state_path, output_path, False)
            self.assertIn(
                "heartbeat_recovered=true",
                output_path.read_text(encoding="utf-8"),
            )
            self._run_heartbeat_workflow_step(
                save_script, checkout, runner_temp
            )
            durable_state = self._run_git(
                remote,
                "show",
                "refs/heads/sepolia-heartbeat-state:"
                "sepolia-heartbeat-alert-state.json",
            )
            self.assertFalse(
                json.loads(durable_state.stdout)["missing_heartbeat"]
            )

            output_path.write_text("", encoding="utf-8")
            self._run_heartbeat_workflow_step(
                load_script, checkout, runner_temp
            )
            self._assess_heartbeat(state_path, output_path, False)
            transition_output = output_path.read_text(encoding="utf-8")
            self.assertIn("heartbeat_recovered=false", transition_output)
            self.assertIn("heartbeat_alert_due=false", transition_output)

    def test_first_heartbeat_check_creates_the_durable_state_branch(self):
        watchdog = WATCHDOG_WORKFLOW_PATH.read_text(encoding="utf-8")
        load_script = workflow_step_script(
            watchdog,
            "Load heartbeat alert state from its durable branch",
        )
        save_script = workflow_step_script(
            watchdog,
            "Save heartbeat alert state for the next check",
        )

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            remote, checkout = self._make_heartbeat_state_repository(root, None)
            runner_temp = root / "runner-temp"
            runner_temp.mkdir()
            state_path = runner_temp / "sepolia-heartbeat-alert-state.json"
            base_path = runner_temp / "sepolia-heartbeat-alert-state.base"
            output_path = runner_temp / "github-output.txt"

            self._run_heartbeat_workflow_step(
                load_script, checkout, runner_temp
            )
            self.assertEqual(base_path.read_text(encoding="utf-8"), "")
            self.assertFalse(state_path.exists())
            self._assess_heartbeat(state_path, output_path, True)
            self.assertIn(
                "heartbeat_alert_due=true",
                output_path.read_text(encoding="utf-8"),
            )
            self._run_heartbeat_workflow_step(
                save_script, checkout, runner_temp
            )

            durable_state = self._run_git(
                remote,
                "show",
                "refs/heads/sepolia-heartbeat-state:"
                "sepolia-heartbeat-alert-state.json",
            )
            self.assertTrue(
                json.loads(durable_state.stdout)["missing_heartbeat"]
            )

    def test_github_api_recovery_persists_without_changing_heartbeat_state(self):
        watchdog = WATCHDOG_WORKFLOW_PATH.read_text(encoding="utf-8")
        load_script = workflow_step_script(
            watchdog,
            "Load heartbeat alert state from its durable branch",
        )
        save_script = workflow_step_script(
            watchdog,
            "Save heartbeat alert state for the next check",
        )

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            remote, checkout = self._make_heartbeat_state_repository(root, True)
            runner_temp = root / "runner-temp"
            runner_temp.mkdir()
            state_path = runner_temp / "sepolia-heartbeat-alert-state.json"
            output_path = runner_temp / "github-output.txt"

            self._run_heartbeat_workflow_step(
                load_script, checkout, runner_temp
            )
            self._assess_github_api_verification(
                state_path, output_path, True
            )
            self.assertIn(
                "github_api_recovered=false\n",
                output_path.read_text(encoding="utf-8"),
            )
            self.assertTrue(
                json.loads(state_path.read_text(encoding="utf-8"))[
                    "missing_heartbeat"
                ]
            )
            self._run_heartbeat_workflow_step(
                save_script, checkout, runner_temp
            )

            durable_failure_state = self._run_git(
                remote,
                "show",
                "refs/heads/sepolia-heartbeat-state:"
                "sepolia-heartbeat-alert-state.json",
            )
            self.assertEqual(
                json.loads(durable_failure_state.stdout),
                {
                    "schema_version": 1,
                    "missing_heartbeat": True,
                    "github_api_verification_failed": True,
                },
            )

            output_path.write_text("", encoding="utf-8")
            self._run_heartbeat_workflow_step(
                load_script, checkout, runner_temp
            )
            self._assess_github_api_verification(
                state_path, output_path, False
            )
            self.assertIn(
                "github_api_recovered=true\n",
                output_path.read_text(encoding="utf-8"),
            )
            self.assertTrue(
                json.loads(state_path.read_text(encoding="utf-8"))[
                    "missing_heartbeat"
                ]
            )
            self._assess_heartbeat(state_path, output_path, True)
            outputs = output_path.read_text(encoding="utf-8")
            self.assertIn("github_api_recovered=true\n", outputs)
            self.assertIn("heartbeat_alert_due=false\n", outputs)
            self.assertIn("heartbeat_recovered=false\n", outputs)
            self._run_heartbeat_workflow_step(
                save_script, checkout, runner_temp
            )

            durable_recovered_state = self._run_git(
                remote,
                "show",
                "refs/heads/sepolia-heartbeat-state:"
                "sepolia-heartbeat-alert-state.json",
            )
            self.assertEqual(
                json.loads(durable_recovered_state.stdout),
                {
                    "schema_version": 1,
                    "missing_heartbeat": True,
                    "github_api_verification_failed": False,
                },
            )

            output_path.write_text("", encoding="utf-8")
            self._run_heartbeat_workflow_step(
                load_script, checkout, runner_temp
            )
            self._assess_github_api_verification(
                state_path, output_path, False
            )
            self.assertIn(
                "github_api_recovered=false\n",
                output_path.read_text(encoding="utf-8"),
            )
            self.assertTrue(
                json.loads(state_path.read_text(encoding="utf-8"))[
                    "missing_heartbeat"
                ]
            )

    def test_stale_heartbeat_writer_cannot_overwrite_a_newer_transition(self):
        watchdog = WATCHDOG_WORKFLOW_PATH.read_text(encoding="utf-8")
        load_script = workflow_step_script(
            watchdog,
            "Load heartbeat alert state from its durable branch",
        )
        save_script = workflow_step_script(
            watchdog,
            "Save heartbeat alert state for the next check",
        )

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            remote, checkout = self._make_heartbeat_state_repository(root, True)
            runner_temp = root / "runner-temp"
            runner_temp.mkdir()
            state_path = runner_temp / "sepolia-heartbeat-alert-state.json"
            output_path = runner_temp / "github-output.txt"

            self._run_heartbeat_workflow_step(
                load_script, checkout, runner_temp
            )
            self._assess_heartbeat(state_path, output_path, False)

            competitor = root / "competitor"
            self._run_git(
                root,
                "clone",
                str(remote),
                str(competitor),
            )
            self._run_git(
                competitor,
                "fetch",
                "origin",
                "refs/heads/sepolia-heartbeat-state",
            )
            self._run_git(
                competitor,
                "switch",
                "--detach",
                "FETCH_HEAD",
            )
            self._run_git(
                competitor,
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.com",
                "commit",
                "--allow-empty",
                "-m",
                "newer heartbeat transition",
            )
            self._run_git(
                competitor,
                "push",
                "origin",
                "HEAD:refs/heads/sepolia-heartbeat-state",
            )

            save_result = self._run_heartbeat_workflow_step(
                save_script,
                checkout,
                runner_temp,
                check=False,
            )
            self.assertNotEqual(save_result.returncode, 0)
            self.assertIn("refusing to overwrite it", save_result.stderr)
            durable_state = self._run_git(
                remote,
                "show",
                "refs/heads/sepolia-heartbeat-state:"
                "sepolia-heartbeat-alert-state.json",
            )
            self.assertTrue(
                json.loads(durable_state.stdout)["missing_heartbeat"]
            )

    def test_watchdog_distinguishes_github_api_failure_from_missing_heartbeat(self):
        watchdog = WATCHDOG_WORKFLOW_PATH.read_text(encoding="utf-8")
        script = workflow_step_script(
            watchdog,
            "Check the latest successful scheduled monitor run",
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            bin_dir = Path(temp_dir) / "bin"
            bin_dir.mkdir()
            output_path = Path(temp_dir) / "github-output.txt"
            gh_path = bin_dir / "gh"
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}{os.pathsep}{environment['PATH']}",
                    "GITHUB_OUTPUT": str(output_path),
                    "GITHUB_REPOSITORY": "example/project",
                    "MAX_AGE_HOURS": "8",
                }
            )

            gh_path.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            gh_path.chmod(0o755)
            api_error = subprocess.run(
                ["bash", "-c", script],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(api_error.returncode, 0, api_error.stderr)
            self.assertIn("verification_failed=true\n", output_path.read_text())
            self.assertNotIn("missing=true", output_path.read_text())
            self.assertIn("could not be verified", api_error.stderr)

            gh_path.write_text("#!/bin/sh\nprintf '\\n'\n", encoding="utf-8")
            output_path.write_text("", encoding="utf-8")
            empty_success = subprocess.run(
                ["bash", "-c", script],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(empty_success.returncode, 0, empty_success.stderr)
            output = output_path.read_text(encoding="utf-8")
            self.assertIn("verification_failed=false\n", output)
            self.assertIn("missing=true\n", output)

    def run_history_workflow(self, script, environment, project_dir):
        return subprocess.run(
            ["bash", "-c", script],
            cwd=project_dir,
            env=environment,
            capture_output=True,
            text=True,
            check=False,
        )

    def evaluate_jobs(
        self,
        event_name,
        *,
        test_alert=False,
        check_result="success",
        ref="refs/heads/main",
        measurements_stale="false",
        stale_alert_due="false",
        measurements_recovered="false",
        alert_state_saved="true",
    ):
        context = {
            "event_name": event_name,
            "ref": ref,
            "test_alert": test_alert,
            "check_result": check_result,
            "measurements_stale": measurements_stale,
            "stale_alert_due": stale_alert_due,
            "measurements_recovered": measurements_recovered,
            "alert_state_saved": alert_state_saved,
        }
        return {
            "check": evaluate_condition(self.check_condition, **context),
            "failure": evaluate_condition(self.failure_condition, **context),
            "stale": evaluate_condition(self.stale_condition, **context),
            "recovered": evaluate_condition(self.recovered_condition, **context),
            "test": evaluate_condition(self.test_condition, **context),
        }

    def test_scheduled_and_successful_runs_do_not_enter_alert_paths(self):
        cases = (
            ("scheduled success", "schedule", False, "success"),
            ("manual monitor success", "workflow_dispatch", False, "success"),
        )
        for name, event_name, test_alert, result in cases:
            with self.subTest(name=name):
                jobs = self.evaluate_jobs(
                    event_name, test_alert=test_alert, check_result=result
                )
                self.assertTrue(jobs["check"])
                self.assertFalse(jobs["failure"])
                self.assertFalse(jobs["stale"])
                self.assertFalse(jobs["recovered"])
                self.assertFalse(jobs["test"])

    def test_manual_test_alert_sends_only_the_labeled_test_message(self):
        jobs = self.evaluate_jobs(
            "workflow_dispatch", test_alert=True, check_result="skipped"
        )
        self.assertFalse(jobs["check"])
        self.assertFalse(jobs["failure"])
        self.assertFalse(jobs["stale"])
        self.assertFalse(jobs["recovered"])
        self.assertTrue(jobs["test"])

        for forbidden in (
            "SEPOLIA_RPC_URL",
            "forge test",
            "record-sepolia-liquidity.py",
            "sepolia-liquidity.csv",
            "git add",
            "git commit",
            "git push",
        ):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.test_job)

        self.assertIn("--kind test", self.test_job)
        self.assertIn("Send test notification to the team channel", self.test_job)
        self.assertIn("--send --input", self.test_job)
        self.assertNotIn("curl", self.test_job)

    def test_failed_ordinary_check_enters_only_the_failure_alert_path(self):
        for event_name in ("schedule", "workflow_dispatch"):
            with self.subTest(event_name=event_name):
                jobs = self.evaluate_jobs(
                    event_name,
                    test_alert=False,
                    check_result="failure",
                )
                self.assertTrue(jobs["check"])
                self.assertTrue(jobs["failure"])
                self.assertFalse(jobs["stale"])
                self.assertFalse(jobs["recovered"])
                self.assertFalse(jobs["test"])

        self.assertIn("needs: check", self.failure_job)
        self.assertIn("--kind failure", self.failure_job)
        self.assertIn("Send failure notification to the team channel", self.failure_job)
        self.assertIn("--send --input", self.failure_job)

    def test_stale_history_alert_runs_even_when_the_current_check_fails(self):
        for result in ("success", "failure"):
            with self.subTest(check_result=result):
                jobs = self.evaluate_jobs(
                    "schedule",
                    check_result=result,
                    measurements_stale="true",
                    stale_alert_due="true",
                )
                self.assertTrue(jobs["stale"])

        self.assertIn("needs: check", self.stale_job)
        self.assertIn(
            "needs.check.outputs.stale_alert_due == 'true'",
            self.stale_job,
        )
        self.assertIn("needs.check.outputs.alert_state_saved == 'true'", self.stale_job)
        self.assertIn("--kind stale", self.stale_job)
        self.assertIn("Send stale-history notification", self.stale_job)
        self.assertIn("--send --input", self.stale_job)

    def test_repeated_stale_runs_do_not_resend_and_fresh_runs_notify_recovery(self):
        repeated_stale = self.evaluate_jobs(
            "schedule",
            measurements_stale="true",
            stale_alert_due="false",
        )
        self.assertFalse(repeated_stale["stale"])
        self.assertFalse(repeated_stale["recovered"])

        recovered = self.evaluate_jobs(
            "schedule",
            measurements_recovered="true",
        )
        self.assertFalse(recovered["stale"])
        self.assertTrue(recovered["recovered"])
        self.assertIn("--kind recovery", self.recovered_job)
        self.assertIn("Send monitoring-recovered notification", self.recovered_job)
        self.assertIn(
            "needs.check.outputs.measurements_recovered == 'true'",
            self.recovered_job,
        )
        self.assertIn("needs.check.outputs.alert_state_saved == 'true'", self.recovered_job)

        unsaved_transition = self.evaluate_jobs(
            "schedule",
            measurements_stale="true",
            stale_alert_due="true",
            alert_state_saved="false",
        )
        self.assertFalse(unsaved_transition["stale"])

    def test_freshness_uses_restored_history_after_recording_the_current_run(self):
        run_script = self.check_job[self.check_job.index("        run: |") :]
        restore_position = run_script.index("gh release download")
        freshness_position = run_script.index("--kind freshness")
        recorder_position = run_script.index("python3 scripts/record-sepolia-liquidity.py")

        self.assertLess(restore_position, freshness_position)
        self.assertLess(recorder_position, freshness_position)
        self.assertIn("sepolia-liquidity-alert-state.json", run_script)
        self.assertIn('--state "$alert_state"', run_script)
        self.assertIn('echo "alert_state_saved=true" >> "$GITHUB_OUTPUT"', run_script)
        self.assertIn('SEPOLIA_LIQUIDITY_MAX_AGE_HOURS: "12"', self.workflow)
        self.assertIn(
            "measurements_stale: ${{ steps.monitor.outputs.measurements_stale }}",
            self.check_job,
        )

    def test_failed_check_is_recorded_before_the_workflow_returns_failure(self):
        run_start = self.check_job.index("        run: |")
        run_script = self.check_job[run_start:]

        self.assertLess(run_script.index("set +e"), run_script.index("forge test"))
        self.assertIn('check_status=failed', run_script)
        recorder_position = run_script.index("python3 scripts/record-sepolia-liquidity.py")
        final_exit_position = run_script.index('exit "$test_status"')
        self.assertLess(recorder_position, final_exit_position)

    def test_monitoring_history_uses_releases_instead_of_per_run_git_commits(self):
        run_start = self.check_job.index("        run: |")
        run_script = self.check_job[run_start:]

        self.assertIn("contents: write", self.workflow)
        self.assertIn("GH_TOKEN: ${{ github.token }}", self.check_job)
        self.assertIn("--pending-output", run_script)
        self.assertIn("--archive-dir", run_script)
        self.assertIn("gh release upload", run_script)
        self.assertIn("gh release delete-asset", run_script)
        self.assertNotIn("git commit", run_script)
        self.assertNotIn("git push", run_script)

        pending_upload = run_script.index("upload_state_snapshot 0")
        archive_upload = run_script.index('for archive in "$archive_dir"/*.csv.gz')
        trimmed_upload = run_script.index("upload_state_snapshot 1")
        result_position = run_script.index('exit "$test_status"')
        self.assertLess(pending_upload, archive_upload)
        self.assertLess(archive_upload, trimmed_upload)
        self.assertLess(trimmed_upload, result_position)

    def test_archive_upload_failure_resumes_without_losing_or_duplicating_history(
        self,
    ):
        run_match = re.search(r"(?m)^        run: \|\n", self.check_job)
        self.assertIsNotNone(run_match)
        run_script = textwrap.dedent(self.check_job[run_match.end() :])

        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            project_dir = root / "project"
            release_dir = root / "release-assets"
            bin_dir = root / "bin"
            runner_temp = root / "runner-temp"
            (project_dir / "scripts").mkdir(parents=True)
            (project_dir / "contracts" / "scripts").mkdir(parents=True)
            (project_dir / "monitoring").mkdir()
            release_dir.mkdir()
            bin_dir.mkdir()
            runner_temp.mkdir()
            shutil.copy2(
                REPOSITORY_ROOT / "scripts" / "record-sepolia-liquidity.py",
                project_dir / "scripts" / "record-sepolia-liquidity.py",
            )
            shutil.copy2(
                REPOSITORY_ROOT / "contracts" / "scripts" / "team_alert.py",
                project_dir / "contracts" / "scripts" / "team_alert.py",
            )

            fake_gh = bin_dir / "gh"
            fake_gh.write_text(
                textwrap.dedent(
                    """\
                    #!/usr/bin/env python3
                    import os
                    import shutil
                    import sys
                    from pathlib import Path

                    args = sys.argv[1:]
                    release_dir = Path(os.environ["FAKE_GH_RELEASE_DIR"])
                    call_log = Path(os.environ["FAKE_GH_CALL_LOG"])
                    with call_log.open("a", encoding="utf-8") as log:
                        log.write(" ".join(args) + "\\n")

                    if not args or args[0] != "release":
                        sys.exit("Unexpected gh command")
                    command = args[1]
                    if command == "view":
                        if not release_dir.is_dir():
                            sys.exit(1)
                        for asset in sorted(release_dir.iterdir()):
                            print(asset.name)
                    elif command == "create":
                        release_dir.mkdir(parents=True, exist_ok=True)
                    elif command == "download":
                        name = args[args.index("--pattern") + 1]
                        target_dir = Path(args[args.index("--dir") + 1])
                        target_dir.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(release_dir / name, target_dir / name)
                    elif command == "upload":
                        source = Path(args[3])
                        destination = release_dir / source.name
                        if (
                            source.name == "sepolia-liquidity-archive-2000-02.csv.gz"
                            and not Path(os.environ["FAIL_ARCHIVE_ONCE"]).exists()
                        ):
                            Path(os.environ["FAIL_ARCHIVE_ONCE"]).touch()
                            print(
                                "simulated archive upload interruption",
                                file=sys.stderr,
                            )
                            sys.exit(1)
                        if destination.exists() and "--clobber" not in args:
                            sys.exit("Asset already exists")
                        shutil.copy2(source, destination)
                    elif command == "delete-asset":
                        (release_dir / args[3]).unlink()
                    else:
                        sys.exit(f"Unexpected gh release command: {command}")
                    """
                ),
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)

            fake_forge = bin_dir / "forge"
            fake_forge.write_text(
                "#!/bin/sh\n"
                "echo 'SEPOLIA_MONITOR_METRIC_BLOCK_NUMBER: 9000000'\n"
                "echo 'SEPOLIA_MONITOR_METRIC_QUOTE_LINK_WEI: 400000000000000000'\n"
                "echo 'SEPOLIA_MONITOR_METRIC_ACTIVE_LIQUIDITY: 123456'\n",
                encoding="utf-8",
            )
            fake_forge.chmod(0o755)

            now = datetime.now(timezone.utc)
            rows = [
                {
                    "recorded_at_utc": "2000-01-10T00:00:00Z",
                    "run_id": "jan-measurement-1",
                    "commit_sha": "old",
                    "check_status": "passed",
                    "block_number": "10",
                    "quote_status": "measured",
                    "quote_link_per_dai": "0.3",
                    "quote_link_wei": "300000000000000000",
                    "active_liquidity_raw": "100",
                },
                {
                    "recorded_at_utc": "2000-01-20T00:00:00Z",
                    "run_id": "jan-measurement-2",
                    "commit_sha": "old",
                    "check_status": "passed",
                    "block_number": "20",
                    "quote_status": "measured",
                    "quote_link_per_dai": "0.31",
                    "quote_link_wei": "310000000000000000",
                    "active_liquidity_raw": "110",
                },
                {
                    "recorded_at_utc": "2000-02-10T00:00:00Z",
                    "run_id": "feb-measurement-1",
                    "commit_sha": "old",
                    "check_status": "passed",
                    "block_number": "30",
                    "quote_status": "measured",
                    "quote_link_per_dai": "0.32",
                    "quote_link_wei": "320000000000000000",
                    "active_liquidity_raw": "120",
                },
                {
                    "recorded_at_utc": "2000-02-20T00:00:00Z",
                    "run_id": "feb-measurement-2",
                    "commit_sha": "old",
                    "check_status": "passed",
                    "block_number": "40",
                    "quote_status": "measured",
                    "quote_link_per_dai": "0.33",
                    "quote_link_wei": "330000000000000000",
                    "active_liquidity_raw": "130",
                },
                {
                    "recorded_at_utc": now.strftime("%Y-%m-%dT00:00:00Z"),
                    "run_id": "kept-current",
                    "commit_sha": "current",
                    "check_status": "passed",
                    "block_number": "50",
                    "quote_status": "measured",
                    "quote_link_per_dai": "0.4",
                    "quote_link_wei": "400000000000000000",
                    "active_liquidity_raw": "200",
                },
            ]
            initial_snapshot = release_dir / "sepolia-liquidity-state-100-1-1.csv"
            with initial_snapshot.open("w", encoding="utf-8", newline="") as snapshot:
                writer = csv.DictWriter(snapshot, fieldnames=HISTORY_FIELDS)
                writer.writeheader()
                writer.writerows(rows)
            (release_dir / "sepolia-liquidity-alert-state.json").write_text(
                '{"schema_version": 1, "stale": true}\n',
                encoding="utf-8",
            )

            call_log = root / "gh-calls.txt"
            fail_marker = root / "failed-once"
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}{os.pathsep}{environment['PATH']}",
                    "FAKE_GH_RELEASE_DIR": str(release_dir),
                    "FAKE_GH_CALL_LOG": str(call_log),
                    "FAIL_ARCHIVE_ONCE": str(fail_marker),
                    "GITHUB_OUTPUT": str(root / "github-output-first.txt"),
                    "GITHUB_RUN_ID": "200",
                    "GITHUB_RUN_ATTEMPT": "1",
                    "GITHUB_SHA": "current",
                    "RUNNER_TEMP": str(runner_temp),
                    "SEPOLIA_LIQUIDITY_MAX_AGE_HOURS": "12",
                }
            )

            interrupted = self.run_history_workflow(
                run_script, environment, project_dir
            )
            self.assertNotEqual(interrupted.returncode, 0, interrupted.stdout)
            self.assertIn("simulated archive upload interruption", interrupted.stderr)
            self.assertTrue(
                (release_dir / "sepolia-liquidity-state-200-1-0.csv").exists()
            )
            self.assertTrue(
                (release_dir / "sepolia-liquidity-archive-2000-01.csv.gz").exists()
            )
            self.assertFalse(
                (release_dir / "sepolia-liquidity-archive-2000-02.csv.gz").exists()
            )
            with (release_dir / "sepolia-liquidity-state-200-1-0.csv").open(
                encoding="utf-8", newline=""
            ) as pending_snapshot:
                pending_rows = list(csv.DictReader(pending_snapshot))
            self.assertEqual(
                [row["run_id"] for row in pending_rows],
                [row["run_id"] for row in rows] + ["200"],
            )
            self.assertEqual(
                sum(row["run_id"] == "200" for row in pending_rows), 1
            )

            environment["GITHUB_RUN_ATTEMPT"] = "2"
            environment["GITHUB_OUTPUT"] = str(root / "github-output-second.txt")
            resumed = self.run_history_workflow(run_script, environment, project_dir)
            self.assertEqual(resumed.returncode, 0, resumed.stderr)
            self.assertIn(
                "measurements_recovered=true\n",
                Path(environment["GITHUB_OUTPUT"]).read_text(encoding="utf-8"),
            )
            self.assertIn(
                "alert_state_saved=true\n",
                Path(environment["GITHUB_OUTPUT"]).read_text(encoding="utf-8"),
            )

            final_snapshot = release_dir / "sepolia-liquidity-state-200-2-1.csv"
            self.assertTrue(final_snapshot.exists())
            state_snapshots = sorted(
                path.name
                for path in release_dir.glob("sepolia-liquidity-state-*.csv")
            )
            self.assertEqual(state_snapshots, [final_snapshot.name])
            with final_snapshot.open(encoding="utf-8", newline="") as snapshot:
                active_rows = list(csv.DictReader(snapshot))
            self.assertEqual(
                [row["run_id"] for row in active_rows],
                ["kept-current", "200"],
            )
            self.assertEqual(
                sum(row["run_id"] == "200" for row in active_rows), 1
            )

            expected_archive_rows = {
                "2000-01": rows[:2],
                "2000-02": rows[2:4],
            }
            archived_runs = []
            for month, expected_rows in expected_archive_rows.items():
                archive_path = (
                    release_dir / f"sepolia-liquidity-archive-{month}.csv.gz"
                )
                self.assertTrue(archive_path.exists())
                with gzip.open(
                    archive_path, "rt", encoding="utf-8", newline=""
                ) as archive:
                    archive_rows = list(csv.DictReader(archive))
                actual_runs = [row["run_id"] for row in archive_rows]
                self.assertEqual(archive_rows, expected_rows)
                self.assertEqual(len(actual_runs), len(set(actual_runs)))
                archived_runs.extend(actual_runs)

            self.assertEqual(
                sorted(archived_runs),
                [
                    "feb-measurement-1",
                    "feb-measurement-2",
                    "jan-measurement-1",
                    "jan-measurement-2",
                ],
            )
            self.assertEqual(len(archived_runs), len(set(archived_runs)))
            alert_state = release_dir / "sepolia-liquidity-alert-state.json"
            self.assertTrue(alert_state.exists())
            self.assertEqual(
                json.loads(alert_state.read_text(encoding="utf-8")),
                {"schema_version": 1, "stale": False},
            )
            self.assertNotIn("webhook", alert_state.read_text(encoding="utf-8").lower())

            calls = call_log.read_text(encoding="utf-8").splitlines()
            pending_upload = calls.index(
                "release upload sepolia-liquidity-history "
                f"{runner_temp}/sepolia-liquidity-state-200-1-0.csv"
            )
            archive_dir = runner_temp / "sepolia-liquidity-archives"
            january_failure_run_upload = calls.index(
                f"release upload sepolia-liquidity-history "
                f"{archive_dir}/sepolia-liquidity-archive-2000-01.csv.gz --clobber"
            )
            february_failure_run_upload = calls.index(
                f"release upload sepolia-liquidity-history "
                f"{archive_dir}/sepolia-liquidity-archive-2000-02.csv.gz --clobber"
            )
            self.assertLess(pending_upload, january_failure_run_upload)
            self.assertLess(january_failure_run_upload, february_failure_run_upload)
            self.assertTrue(
                any(
                    "release download sepolia-liquidity-history --pattern "
                    "sepolia-liquidity-alert-state.json" in call
                    for call in calls
                )
            )

    def test_manual_test_alert_is_limited_to_main(self):
        jobs = self.evaluate_jobs(
            "workflow_dispatch",
            test_alert=True,
            check_result="skipped",
            ref="refs/heads/feature",
        )
        self.assertFalse(jobs["check"])
        self.assertFalse(jobs["failure"])
        self.assertFalse(jobs["test"])

    def test_test_alert_uses_separate_concurrency_from_monitoring(self):
        test_alert_group = evaluate_concurrency_group(
            self.concurrency_group,
            event_name="workflow_dispatch",
            test_alert=True,
        )
        scheduled_group = evaluate_concurrency_group(
            self.concurrency_group,
            event_name="schedule",
            test_alert=False,
        )
        manual_monitor_group = evaluate_concurrency_group(
            self.concurrency_group,
            event_name="workflow_dispatch",
            test_alert=False,
        )

        self.assertEqual(test_alert_group, "check-sepolia-liquidity-test-alert")
        self.assertEqual(scheduled_group, "check-sepolia-liquidity")
        self.assertEqual(manual_monitor_group, "check-sepolia-liquidity")
        self.assertEqual(scheduled_group, manual_monitor_group)
        self.assertNotEqual(test_alert_group, scheduled_group)


if __name__ == "__main__":
    unittest.main()