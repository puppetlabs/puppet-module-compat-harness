"""Tests for the per-module `ruby_version` override (docs/module-ruby-version-override.md).

Covers: schema + profile-key validation, build_matrix emission, and the
run-module-test action's resolve step (module override vs profile fallback).
"""
import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VALIDATOR = ROOT / "scripts" / "validate_modules_config.py"
SCHEMA = ROOT / "config" / "modules.schema.json"
PROFILES = ROOT / "profiles" / "puppet_profiles.json"
BUILD_MATRIX = ROOT / "scripts" / "build_matrix.rb"
ACTION = ROOT / ".github" / "actions" / "run-module-test" / "action.yml"

BASE_MODULE = {"repo": "https://github.com/example/puppet-foo", "id": "example-foo",
               "acceptance": {"enabled": False, "status": "none"}}


def run_validator(modules, profiles_path=PROFILES):
    with tempfile.TemporaryDirectory() as d:
        cfg = Path(d, "modules.json")
        cfg.write_text(json.dumps({"modules": modules}))
        p = subprocess.run(
            [sys.executable, str(VALIDATOR), "--config", str(cfg), "--schema", str(SCHEMA),
             "--profiles", str(profiles_path)],
            capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


def module_with(ruby_version):
    m = copy.deepcopy(BASE_MODULE)
    m["ruby_version"] = ruby_version
    return m


class ValidatorTests(unittest.TestCase):
    def test_no_override_ok(self):
        rc, out = run_validator([BASE_MODULE])
        self.assertEqual(rc, 0, out)

    def test_valid_map_ok(self):
        rc, out = run_validator([module_with(
            {"8-latest-maintained": "3.4", "8-previous-maintained": "3.4"})])
        self.assertEqual(rc, 0, out)

    def test_valid_two_digit_minor_ok(self):
        rc, out = run_validator([module_with({"9-latest-maintained": "4.10"})])
        self.assertEqual(rc, 0, out)

    def test_bad_values_rejected(self):
        bad = ["3", "3.4.1", "", "v3.4", "3.4 ", "3.x", None, 3.4, 3, ["3.4"], {"a": "3.4"}]
        for value in bad:
            with self.subTest(value=value):
                rc, out = run_validator([module_with({"8-latest-maintained": value})])
                self.assertNotEqual(rc, 0, out)

    def test_non_object_rejected(self):
        for value in ["3.4", ["8-latest-maintained"], 3.4, None, True]:
            with self.subTest(value=value):
                rc, _ = run_validator([module_with(value)])
                self.assertNotEqual(rc, 0)

    def test_empty_map_rejected(self):
        rc, _ = run_validator([module_with({})])
        self.assertNotEqual(rc, 0)

    def test_unknown_profile_key_rejected(self):
        for key in ["8", "9", "8-latest-maintaned", "8-Latest-Maintained", "", " 8-latest-maintained"]:
            with self.subTest(key=key):
                rc, out = run_validator([module_with({key: "3.4"})])
                self.assertNotEqual(rc, 0, out)

    def test_unknown_key_error_names_module_and_key(self):
        rc, out = run_validator([BASE_MODULE, module_with({"8": "3.4"})])
        self.assertNotEqual(rc, 0)
        self.assertIn("$.modules[1].ruby_version", out)
        self.assertIn("'8'", out)
        self.assertIn("8-latest-maintained", out)  # lists known profiles

    def test_mixed_valid_and_unknown_key_rejected(self):
        rc, _ = run_validator([module_with({"8-latest-maintained": "3.4", "nope": "3.4"})])
        self.assertNotEqual(rc, 0)

    def test_profiles_flag_is_honoured(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d, "profiles.json")
            p.write_text(json.dumps({"profiles": [{"name": "custom-profile"}]}))
            rc, out = run_validator([module_with({"custom-profile": "3.3"})], p)
            self.assertEqual(rc, 0, out)
            rc, _ = run_validator([module_with({"8-latest-maintained": "3.3"})], p)
            self.assertNotEqual(rc, 0)

    def test_repo_config_is_valid(self):
        p = subprocess.run(
            [sys.executable, str(VALIDATOR), "--config", str(ROOT / "config" / "modules.json"),
             "--schema", str(SCHEMA)], capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)


@unittest.skipUnless(shutil.which("ruby"), "ruby not available")
class BuildMatrixTests(unittest.TestCase):
    def matrix(self, modules):
        env = {k: v for k, v in os.environ.items() if k not in ("RUN_ALL", "INCLUDE_IDS")}
        p = subprocess.run(["ruby", str(BUILD_MATRIX), json.dumps(modules)],
                           capture_output=True, text=True, env=env, cwd=ROOT)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    @staticmethod
    def acceptance_module(rv=None):
        m = {"repo": "https://github.com/example/puppet-foo", "id": "foo",
             "acceptance": {"enabled": True, "targets": [
                 {"name": "docker-t", "setfile": "ubuntu24"},
                 {"name": "vm-t", "provisioner": "gcp", "image": "debian-13"}]}}
        if rv is not None:
            m["ruby_version"] = rv
        return m

    def test_default_is_empty_map_on_all_lanes(self):
        out = self.matrix([self.acceptance_module()])
        for key in ("unit_matrix", "acceptance_matrix", "vm_acceptance_matrix"):
            self.assertEqual(len(out[key]), 1, key)
            self.assertEqual(out[key][0]["ruby_version"], {}, key)

    def test_map_passed_through_on_all_lanes(self):
        rv = {"8-latest-maintained": "3.4", "8-previous-maintained": "3.4"}
        out = self.matrix([self.acceptance_module(rv)])
        for key in ("unit_matrix", "acceptance_matrix", "vm_acceptance_matrix"):
            self.assertEqual(out[key][0]["ruby_version"], rv, key)

    def test_override_is_per_module(self):
        a = {"repo": "https://github.com/example/a", "id": "a", "ruby_version": {"8-latest-maintained": "3.4"}}
        b = {"repo": "https://github.com/example/b", "id": "b"}
        rows = {r["id"]: r["ruby_version"] for r in self.matrix([a, b])["unit_matrix"]}
        self.assertEqual(rows, {"a": {"8-latest-maintained": "3.4"}, "b": {}})


def _resolve_step_script():
    import yaml
    action = yaml.safe_load(ACTION.read_text())
    step = next(s for s in action["runs"]["steps"] if s.get("id") == "resolve_ruby")
    return step["run"]


@unittest.skipUnless(shutil.which("bash") and shutil.which("python"), "bash/python not available")
class ActionResolveStepTests(unittest.TestCase):
    """Runs the real `resolve_ruby` step script from action.yml in a temp dir."""

    @classmethod
    def setUpClass(cls):
        cls.script = _resolve_step_script()

    def resolve(self, profile, overrides):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "profiles").mkdir()
            shutil.copy(PROFILES, Path(d) / "profiles" / "puppet_profiles.json")
            out = Path(d) / "gh_output"
            out.touch()
            env = dict(os.environ, PROFILE_NAME=profile, GITHUB_OUTPUT=str(out))
            if overrides is None:
                env.pop("RUBY_VERSION_OVERRIDES", None)
            else:
                env["RUBY_VERSION_OVERRIDES"] = overrides
            p = subprocess.run(["bash", "-c", self.script], cwd=d, env=env,
                               capture_output=True, text=True)
            outputs = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
        return p, outputs

    def test_profile_fallback_when_no_override(self):
        for overrides in ["{}", "", None, "null", "[]", '"x"']:
            with self.subTest(overrides=overrides):
                p, o = self.resolve("8-latest-maintained", overrides)
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertEqual(o, {"version": "3.2", "source": "profile"})

    def test_module_override_applies_to_listed_profile(self):
        ov = json.dumps({"8-latest-maintained": "3.4", "8-previous-maintained": "3.4"})
        for prof in ("8-latest-maintained", "8-previous-maintained"):
            p, o = self.resolve(prof, ov)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(o, {"version": "3.4", "source": "module"})

    def test_unlisted_profile_unaffected(self):
        ov = json.dumps({"8-latest-maintained": "3.4"})
        p, o = self.resolve("9-latest-maintained", ov)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(o, {"version": "4.0", "source": "profile"})
        p, o = self.resolve("8-previous-maintained", ov)
        self.assertEqual(o, {"version": "3.2", "source": "profile"})

    def test_override_may_equal_profile_value_but_source_is_module(self):
        p, o = self.resolve("8-latest-maintained", json.dumps({"8-latest-maintained": "3.2"}))
        self.assertEqual(o, {"version": "3.2", "source": "module"})

    def test_invalid_override_values_fail_closed(self):
        for bad in ["3", "3.4.1", "", None, 3.4, ["3.4"], "3.4; echo pwned"]:
            with self.subTest(value=bad):
                p, o = self.resolve("8-latest-maintained", json.dumps({"8-latest-maintained": bad}))
                self.assertNotEqual(p.returncode, 0)
                self.assertNotIn("version", o)

    def test_unknown_profile_fails(self):
        p, _ = self.resolve("nope", "{}")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("not found", p.stderr)

    def test_malformed_overrides_json_fails(self):
        p, _ = self.resolve("8-latest-maintained", "{not json")
        self.assertNotEqual(p.returncode, 0)

    def test_overrides_not_interpolated_into_script(self):
        self.assertNotIn("inputs.ruby-version-overrides", self.script)
        self.assertNotIn("inputs.profile", self.script)


if __name__ == "__main__":
    unittest.main()
