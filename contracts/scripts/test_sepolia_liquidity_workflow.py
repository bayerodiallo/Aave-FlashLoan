import ast
import re
import unittest
from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = (
    REPOSITORY_ROOT / ".github" / "workflows" / "check-sepolia-liquidity.yml"
)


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


def evaluate_condition(
    condition,
    *,
    event_name,
    ref,
    test_alert,
    check_result,
    measurements_stale="false",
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
                "outputs": {"measurements_stale": measurements_stale.title()},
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
        cls.test_job = extract_job(cls.workflow, "notify-test")
        cls.check_condition = job_condition(cls.check_job)
        cls.failure_condition = job_condition(cls.failure_job)
        cls.stale_condition = job_condition(cls.stale_job)
        cls.test_condition = job_condition(cls.test_job)

    def evaluate_jobs(
        self,
        event_name,
        *,
        test_alert=False,
        check_result="success",
        ref="refs/heads/main",
        measurements_stale="false",
    ):
        context = {
            "event_name": event_name,
            "ref": ref,
            "test_alert": test_alert,
            "check_result": check_result,
            "measurements_stale": measurements_stale,
        }
        return {
            "check": evaluate_condition(self.check_condition, **context),
            "failure": evaluate_condition(self.failure_condition, **context),
            "stale": evaluate_condition(self.stale_condition, **context),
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
                self.assertFalse(jobs["test"])

    def test_manual_test_alert_sends_only_the_labeled_test_message(self):
        jobs = self.evaluate_jobs(
            "workflow_dispatch", test_alert=True, check_result="skipped"
        )
        self.assertFalse(jobs["check"])
        self.assertFalse(jobs["failure"])
        self.assertFalse(jobs["stale"])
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
                )
                self.assertTrue(jobs["stale"])

        self.assertIn("needs: check", self.stale_job)
        self.assertIn(
            "needs.check.outputs.measurements_stale == 'true'",
            self.stale_job,
        )
        self.assertIn("--kind stale", self.stale_job)
        self.assertIn("Send stale-history notification", self.stale_job)
        self.assertIn("--send --input", self.stale_job)

    def test_freshness_uses_restored_history_before_recording_a_new_run(self):
        run_script = self.check_job[self.check_job.index("        run: |") :]
        restore_position = run_script.index("gh release download")
        freshness_position = run_script.index("--kind freshness")
        recorder_position = run_script.index("python3 scripts/record-sepolia-liquidity.py")

        self.assertLess(restore_position, freshness_position)
        self.assertLess(freshness_position, recorder_position)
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