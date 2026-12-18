"""Tests for the multi-host acceptance config plumbing (docs/multi-host-acceptance-design.md).

Covers: schema + validator accept/reject cases for acceptanceTarget.hosts and
acceptance_rake_task, build_matrix emission (and byte-identical output for
targets that use neither), and the run-module-test action's flag forwarding.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VALIDATOR = ROOT / "scripts" / "validate_modules_config.py"
SCHEMA = ROOT / "config" / "modules.schema.json"
BUILD_MATRIX = ROOT / "scripts" / "build_matrix.rb"
ACTION = ROOT / ".github" / "actions" / "run-module-test" / "action.yml"
FIXTURES = ROOT / "tests" / "fixtures"
IMAGE = "rocky-linux-cloud/rocky-linux-9"


def hosts3():
    return [
        {"name": "nfs-server", "image": IMAGE, "roles": ["default", "master", "nfs_server"]},
        {"name": "nfs-server2", "image": IMAGE, "roles": ["nfs_server"]},
        {"name": "nfs-client", "image": IMAGE, "roles": ["nfs_client"]},
    ]


def module_with_target(target):
    return {"repo": "https://github.com/example/puppet-foo", "id": "example-foo",
            "acceptance": {"enabled": True, "status": "running", "targets": [target]}}


def multi_target(**overrides):
    t = {"name": "el9-gcp-3host", "provisioner": "gcp", "hosts": hosts3(),
         "acceptance_rake_task": "beaker:suites[default,harness-multihost]",
         "beaker_env": {"BEAKER_provision": "no"}}
    t.update(overrides)
    return t


def run_validator(modules):
    with tempfile.TemporaryDirectory() as d:
        cfg = Path(d, "modules.json")
        cfg.write_text(json.dumps({"modules": modules}))
        p = subprocess.run([sys.executable, str(VALIDATOR), "--config", str(cfg), "--schema", str(SCHEMA)],
                           capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


class ValidatorTests(unittest.TestCase):
    def assert_valid(self, target):
        rc, out = run_validator([module_with_target(target)])
        self.assertEqual(rc, 0, out)

    def assert_invalid(self, target, expect=None):
        rc, out = run_validator([module_with_target(target)])
        self.assertNotEqual(rc, 0, out)
        if expect:
            self.assertIn(expect, out)

    def test_valid_multi_host_target(self):
        self.assert_valid(multi_target())

    def test_valid_multi_host_without_rake_task(self):
        t = multi_target()
        del t["acceptance_rake_task"]
        self.assert_valid(t)

    def test_single_image_gcp_target_still_valid(self):
        self.assert_valid({"name": "t", "provisioner": "gcp", "image": IMAGE, "vm_setup_commands": ["true"]})

    def test_image_and_hosts_together_rejected(self):
        self.assert_invalid(multi_target(image=IMAGE))

    def test_neither_image_nor_hosts_rejected(self):
        self.assert_invalid({"name": "t", "provisioner": "gcp"})

    def test_fewer_than_two_hosts_rejected(self):
        self.assert_invalid(multi_target(hosts=hosts3()[:1]))
        self.assert_invalid(multi_target(hosts=[]))

    def test_duplicate_host_names_rejected(self):
        hosts = hosts3()
        hosts[2]["name"] = "nfs-server"
        self.assert_invalid(multi_target(hosts=hosts), "duplicate host name(s): nfs-server")

    def test_no_default_role_rejected(self):
        hosts = hosts3()
        hosts[0]["roles"] = ["master"]
        self.assert_invalid(multi_target(hosts=hosts), "exactly one host must have the 'default' role, found 0")

    def test_two_default_roles_rejected(self):
        hosts = hosts3()
        hosts[2]["roles"].append("default")
        self.assert_invalid(multi_target(hosts=hosts), "found 2 (nfs-server, nfs-client)")

    def test_bad_host_shapes_rejected(self):
        for mutate in (lambda h: h[0].pop("roles"), lambda h: h[0].pop("image"), lambda h: h[0].pop("name"),
                       lambda h: h[0].update(roles=[]), lambda h: h[0].update(roles=["a", "a"]),
                       lambda h: h[0].update(name="Has_Underscore"), lambda h: h[0].update(name=""),
                       lambda h: h[0].update(extra="x")):
            with self.subTest():
                hosts = hosts3()
                mutate(hosts)
                self.assert_invalid(multi_target(hosts=hosts))

    def test_hosts_not_allowed_for_docker(self):
        self.assert_invalid({"name": "t", "setfile": "ubuntu24", "hosts": hosts3()})
        self.assert_invalid({"name": "t", "provisioner": "docker", "setfile": "ubuntu24", "hosts": hosts3()})

    def test_acceptance_rake_task_not_allowed_for_docker(self):
        self.assert_invalid({"name": "t", "setfile": "ubuntu24", "acceptance_rake_task": "beaker"})

    def test_rake_task_shape(self):
        for ok in ("beaker", "beaker:suites", "beaker:suites[default,harness-multihost]"):
            with self.subTest(ok=ok):
                self.assert_valid(multi_target(acceptance_rake_task=ok))
        for bad in ("", "beaker; rm -rf /", "beaker suites", "$(id)", "beaker:suites[default"):
            with self.subTest(bad=bad):
                self.assert_invalid(multi_target(acceptance_rake_task=bad))

    def test_rake_task_must_not_start_with_a_dash_or_end_in_a_newline(self):
        # A leading '-' would be parsed by rake as an option (e.g. -f <file>).
        for bad in ("-f", "--trace", "-T", "-x[a,b]", "beaker\n", "beaker:suites[default]\n"):
            with self.subTest(bad=bad):
                self.assert_invalid(multi_target(acceptance_rake_task=bad))
        # ...but a dash inside the name (or an underscore start) is fine.
        for ok in ("_private", "beaker:suites-x", "a-b[c-d]"):
            with self.subTest(ok=ok):
                self.assert_valid(multi_target(acceptance_rake_task=ok))

    def test_schema_pattern_itself_rejects_a_leading_dash(self):
        pattern = json.loads(SCHEMA.read_text(encoding="utf-8"))["$defs"]["acceptanceTarget"]["properties"]["acceptance_rake_task"]["pattern"]
        self.assertTrue(re.search(pattern, "beaker:suites[default,x]"))
        self.assertFalse(re.search(pattern, "-f evil.rb"))
        self.assertFalse(re.search(pattern, "--trace"))

    def test_host_names_and_roles_with_trailing_newline_or_traversal_rejected(self):
        # Python's `$` matches before a trailing newline, so the schema alone lets
        # "name\n" through; the validator's fullmatch twin must catch it.
        for bad_name in ("nfs-server\n", "..", "../x", "a/b", "Upper", "a\nb"):
            with self.subTest(name=bad_name):
                hosts = hosts3()
                hosts[0]["name"] = bad_name
                self.assert_invalid(multi_target(hosts=hosts))
        for bad_role in ("default\n", "a b", "a;b", "a/b"):
            with self.subTest(role=bad_role):
                hosts = hosts3()
                hosts[1]["roles"] = ["nfs_server", bad_role]
                self.assert_invalid(multi_target(hosts=hosts))

    def test_repo_config_still_valid(self):
        p = subprocess.run([sys.executable, str(VALIDATOR), "--config", str(ROOT / "config" / "modules.json"),
                            "--schema", str(SCHEMA)], capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)


@unittest.skipUnless(shutil.which("ruby"), "ruby not available")
class BuildMatrixTests(unittest.TestCase):
    def raw(self, modules_json_text):
        env = {k: v for k, v in os.environ.items() if k not in ("RUN_ALL", "INCLUDE_IDS")}
        p = subprocess.run(["ruby", str(BUILD_MATRIX), modules_json_text], capture_output=True, text=True,
                           env=env, cwd=ROOT, encoding="utf-8")
        self.assertEqual(p.returncode, 0, p.stderr)
        return p.stdout

    def test_existing_targets_are_byte_identical_to_the_pre_multi_host_baseline(self):
        # Baseline generated by scripts/build_matrix.rb BEFORE the multi-host change,
        # from a fixture covering docker + gcp targets, ruby_version, prereqs, beaker_env.
        out = self.raw((FIXTURES / "build_matrix_modules.json").read_text(encoding="utf-8"))
        expected = (FIXTURES / "build_matrix_baseline.json").read_text(encoding="utf-8")
        self.assertEqual(out.replace("\r\n", "\n"), expected.replace("\r\n", "\n"))

    def test_real_config_rows_carry_no_multi_host_keys_while_no_module_uses_them(self):
        out = json.loads(self.raw(""))
        configured = json.loads((ROOT / "config" / "modules.json").read_text(encoding="utf-8"))
        uses_hosts = any("hosts" in t or "acceptance_rake_task" in t
                         for m in configured["modules"] for t in (m.get("acceptance") or {}).get("targets", []))
        if uses_hosts:
            self.skipTest("a module now uses multi-host; the baseline test above is the regression guard")
        for lane in ("unit_matrix", "acceptance_matrix", "vm_acceptance_matrix"):
            for row in out[lane]:
                self.assertNotIn("vm_hosts", row)
                self.assertNotIn("acceptance_rake_task", row)

    def vm_row(self, target):
        out = json.loads(self.raw(json.dumps([module_with_target(target)])))
        self.assertEqual(len(out["vm_acceptance_matrix"]), 1)
        self.assertEqual(out["acceptance_matrix"], [])
        return out["vm_acceptance_matrix"][0]

    def test_multi_host_row_has_hosts_and_rake_task_and_no_image(self):
        row = self.vm_row(multi_target())
        self.assertEqual(row["vm_hosts"], hosts3())
        self.assertEqual(row["acceptance_rake_task"], "beaker:suites[default,harness-multihost]")
        self.assertNotIn("image", row)
        self.assertEqual(row["provisioner"], "gcp")
        self.assertEqual(row["vm_setup_commands"], [])
        self.assertEqual(row["beaker_env"], {"BEAKER_provision": "no"})

    def test_rake_task_alone_is_emitted_without_vm_hosts(self):
        row = self.vm_row({"name": "t", "provisioner": "gcp", "image": IMAGE, "acceptance_rake_task": "beaker:suites"})
        self.assertEqual(row["image"], IMAGE)
        self.assertEqual(row["acceptance_rake_task"], "beaker:suites")
        self.assertNotIn("vm_hosts", row)

    def test_plain_vm_row_unchanged(self):
        row = self.vm_row({"name": "t", "provisioner": "gcp", "image": IMAGE})
        self.assertEqual(row["image"], IMAGE)
        self.assertNotIn("vm_hosts", row)
        self.assertNotIn("acceptance_rake_task", row)


def _runner_step_script():
    import yaml
    action = yaml.safe_load(ACTION.read_text(encoding="utf-8"))
    step = next(s for s in action["runs"]["steps"] if s.get("id") == "run_runner")
    return step["run"]


@unittest.skipUnless(shutil.which("bash"), "bash not available")
class ActionForwardingTests(unittest.TestCase):
    """Runs the real run_runner step script with the runner replaced by an argv printer."""

    @classmethod
    def setUpClass(cls):
        cls.script = _runner_step_script().replace("ruby bin/puppet-module-tester", "printf '%s\\n'")

    def forwarded(self, **extra):
        env = dict(os.environ, RUNNER_PROFILE="8-latest-maintained", RUNNER_TEST_MODE="acceptance",
                   RUNNER_OUTPUT_DIR="o", RUNNER_ALLOW_ACCEPTANCE="true", RUNNER_BEAKER_SETFILE="",
                   RUNNER_DOCKER_MODE="sshd", RUNNER_INSTALL_PUPPETSERVER="false", RUNNER_SETUP_COMMANDS="[]",
                   RUNNER_PRE_ACCEPTANCE_COMMANDS="[]", RUNNER_PROVISIONER="gcp", RUNNER_VM_IMAGE="",
                   RUNNER_BEAKER_ENV="{}", RUNNER_VM_SETUP_COMMANDS="[]")
        env.update(extra)
        p = subprocess.run(["bash", "-c", self.script], env=env, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        return p.stdout.splitlines()

    def test_flags_forwarded_when_set(self):
        hosts = json.dumps(hosts3(), indent=2)  # toJson pretty-prints (multi-line)
        args = self.forwarded(RUNNER_VM_HOSTS=hosts, RUNNER_ACCEPTANCE_RAKE_TASK="beaker:suites[default,harness-multihost]")
        i = args.index("--vm-hosts")
        self.assertEqual(json.loads("\n".join(args[i + 1:]).split("\n--acceptance-rake-task")[0]), hosts3())
        j = args.index("--acceptance-rake-task")
        self.assertEqual(args[j + 1], "beaker:suites[default,harness-multihost]")

    def test_flags_absent_for_every_empty_spelling(self):
        for hosts in ("", "[]", "null"):
            with self.subTest(hosts=hosts):
                args = self.forwarded(RUNNER_VM_HOSTS=hosts, RUNNER_ACCEPTANCE_RAKE_TASK="")
                self.assertNotIn("--vm-hosts", args)
                self.assertNotIn("--acceptance-rake-task", args)

    def test_flags_absent_when_env_unset(self):
        args = self.forwarded()
        self.assertNotIn("--vm-hosts", args)
        self.assertNotIn("--acceptance-rake-task", args)


class WiringTests(unittest.TestCase):
    def test_both_workflows_pass_the_new_fields_wherever_vm_setup_commands_goes(self):
        for name in ("compatibility-runner-puppet8.yml", "compatibility-runner-puppet9.yml"):
            text = (ROOT / ".github" / "workflows" / name).read_text(encoding="utf-8")
            self.assertEqual(text.count("vm-setup-commands:"), text.count("vm-hosts:"), name)
            self.assertEqual(text.count("vm-setup-commands:"), text.count("acceptance-rake-task:"), name)
            self.assertIn("toJson(matrix.module.vm_hosts)", text)
            self.assertIn("matrix.module.acceptance_rake_task", text)

    def test_action_declares_inputs_with_empty_defaults(self):
        import yaml
        inputs = yaml.safe_load(ACTION.read_text(encoding="utf-8"))["inputs"]
        for name in ("vm-hosts", "acceptance-rake-task"):
            self.assertIn(name, inputs)
            self.assertEqual(inputs[name]["default"], "")
            self.assertFalse(inputs[name]["required"])


if __name__ == "__main__":
    unittest.main()
