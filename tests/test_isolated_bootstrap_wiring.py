"""Wiring tests for the opt-in isolated-bootstrap mode (docs/isolated-bootstrap-design.md).

Covers: the composite action's `isolated-bootstrap` input (default off, passed
to the runner via an env var, only when 'true'), and both runner workflows
(dispatch input + fallback chain forwarded to EVERY run-module-test call).
"""
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
ACTION = ROOT / ".github" / "actions" / "run-module-test" / "action.yml"
WORKFLOWS = [
    ROOT / ".github" / "workflows" / "compatibility-runner-puppet8.yml",
    ROOT / ".github" / "workflows" / "compatibility-runner-puppet9.yml",
]
EXPECTED_EXPR = (
    "${{ github.event.inputs.isolated_bootstrap || vars.PUPPET_ISOLATED_BOOTSTRAP || 'false' }}"
)


def load(path):
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def run_module_test_steps(workflow):
    for job_name, job in workflow["jobs"].items():
        for step in job.get("steps", []):
            if step.get("uses") == "./.github/actions/run-module-test":
                yield job_name, step


class ActionWiring(unittest.TestCase):
    def setUp(self):
        self.action = load(ACTION)
        self.text = ACTION.read_text(encoding="utf-8")

    def test_input_defaults_to_false(self):
        spec = self.action["inputs"]["isolated-bootstrap"]
        self.assertEqual(spec["default"], "false")
        self.assertFalse(spec["required"])

    def test_input_reaches_the_runner_via_env_not_interpolation(self):
        step = next(s for s in self.action["runs"]["steps"] if s.get("id") == "run_runner")
        self.assertEqual(step["env"]["RUNNER_ISOLATED_BOOTSTRAP"], "${{ inputs.isolated-bootstrap }}")
        # never interpolated into the script text
        self.assertNotIn("inputs.isolated-bootstrap", step["run"])

    def test_flag_forwarded_only_when_true(self):
        step = next(s for s in self.action["runs"]["steps"] if s.get("id") == "run_runner")
        self.assertRegex(
            step["run"],
            r'if \[ "\$RUNNER_ISOLATED_BOOTSTRAP" = "true" \]; then\s+runner_args\+=\(--isolated-bootstrap\)\s+fi',
        )
        self.assertEqual(step["run"].count("--isolated-bootstrap"), 1)


class WorkflowWiring(unittest.TestCase):
    def test_dispatch_input_is_a_false_default_choice(self):
        for path in WORKFLOWS:
            with self.subTest(workflow=path.name):
                # PyYAML parses the bare `on:` key as boolean True.
                wf = load(path)
                inputs = wf.get("on", wf.get(True))["workflow_dispatch"]["inputs"]
                spec = inputs["isolated_bootstrap"]
                self.assertEqual(spec["default"], "false")
                self.assertEqual(spec["options"], ["false", "true"])

    def test_every_run_module_test_call_forwards_the_flag(self):
        for path in WORKFLOWS:
            with self.subTest(workflow=path.name):
                steps = list(run_module_test_steps(load(path)))
                # unit + docker acceptance + vm acceptance
                self.assertEqual(sorted(j for j, _ in steps), ["test_acceptance", "test_acceptance_vm", "test_unit"])
                for job, step in steps:
                    self.assertEqual(step["with"].get("isolated-bootstrap"), EXPECTED_EXPR, job)

    def test_run_module_test_call_count_matches_flag_count(self):
        for path in WORKFLOWS:
            text = path.read_text(encoding="utf-8")
            self.assertEqual(
                len(re.findall(r"uses: \./\.github/actions/run-module-test", text)),
                len(re.findall(r"^\s+isolated-bootstrap:", text, re.M)),
                path.name,
            )


if __name__ == "__main__":
    unittest.main()
