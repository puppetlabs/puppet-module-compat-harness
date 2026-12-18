"""Tests for the known-issues mechanism (docs/lean-testing-and-status-ledger-design.md).

Covers: schema + cross-file validator, detect_changes skip rule, the
clear-on-green script, the dashboard annotation, and CI wiring.
"""
import contextlib
import datetime
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import clear_known_issues  # noqa: E402
import detect_changes  # noqa: E402

VALIDATOR = ROOT / "scripts" / "validate_known_issues.py"
RENDER = ROOT / "scripts" / "render_status_dashboard.py"
SCHEMA = ROOT / "config" / "known-issues.schema.json"
PROFILES = ROOT / "profiles" / "puppet_profiles.json"
PREPARE_ACTION = ROOT / ".github" / "actions" / "prepare-test-matrix" / "action.yml"
PUBLISH_ACTION = ROOT / ".github" / "actions" / "publish-compatibility-results" / "action.yml"
WORKFLOWS = {
    "8": ROOT / ".github" / "workflows" / "compatibility-runner-puppet8.yml",
    "9": ROOT / ".github" / "workflows" / "compatibility-runner-puppet9.yml",
}

NOW = datetime.datetime.now(datetime.timezone.utc)


def ts(days_ago):
    return (NOW - datetime.timedelta(days=days_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


def issue(reason="Ruby 4 cap"):
    return {"reason": reason, "since": "2026-12-18"}


def modules_doc(*ids, acceptance=None):
    mods = []
    for module_id in ids:
        mods.append({
            "repo": f"https://github.com/example/{module_id}", "id": module_id,
            "acceptance": acceptance or {"enabled": False, "status": "none"},
        })
    return {"modules": mods}


class TempDirCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = Path(self._tmp.name)

    def write_json(self, name, data):
        path = self.dir / name
        path.write_text(json.dumps(data), encoding="utf-8")
        return path


# --------------------------------------------------------------------------- validator


class ValidatorTests(TempDirCase):
    def run_validator(self, issues, modules=None, raw=None):
        modules_path = self.write_json("modules.json", modules or modules_doc("mod-a", "mod-b"))
        cfg = self.dir / "known-issues.json"
        if raw is not None:
            cfg.write_text(raw, encoding="utf-8")
        elif issues is not None:
            cfg.write_text(json.dumps(issues), encoding="utf-8")
        p = subprocess.run(
            [sys.executable, str(VALIDATOR), "--config", str(cfg), "--schema", str(SCHEMA),
             "--modules", str(modules_path), "--profiles", str(PROFILES)],
            capture_output=True, text=True)
        return p.returncode, p.stdout + p.stderr

    def test_valid_ok(self):
        rc, out = self.run_validator({"mod-a": {"9": issue()}, "mod-b": {"8": issue(), "9": issue()}})
        self.assertEqual(rc, 0, out)

    def test_empty_object_ok(self):
        rc, out = self.run_validator({})
        self.assertEqual(rc, 0, out)

    def test_absent_file_ok(self):
        rc, out = self.run_validator(None)
        self.assertEqual(rc, 0, out)

    def test_unknown_module_id_rejected(self):
        rc, out = self.run_validator({"nope": {"9": issue()}})
        self.assertEqual(rc, 1)
        self.assertIn("not in modules.json", out)

    def test_unknown_major_rejected(self):
        rc, out = self.run_validator({"mod-a": {"7": issue()}})
        self.assertEqual(rc, 1)
        self.assertIn("not a puppet_major", out)

    def test_profile_name_as_major_rejected(self):
        rc, _ = self.run_validator({"mod-a": {"9-latest-maintained": issue()}})
        self.assertEqual(rc, 1)

    def test_missing_reason_rejected(self):
        rc, out = self.run_validator({"mod-a": {"9": {"since": "2026-12-18"}}})
        self.assertEqual(rc, 1)
        self.assertIn("reason", out)

    def test_empty_or_blank_reason_rejected(self):
        for reason in ("", "   "):
            rc, _ = self.run_validator({"mod-a": {"9": {"reason": reason, "since": "2026-12-18"}}})
            self.assertEqual(rc, 1, repr(reason))

    def test_missing_since_rejected(self):
        rc, _ = self.run_validator({"mod-a": {"9": {"reason": "x"}}})
        self.assertEqual(rc, 1)

    def test_bad_date_rejected(self):
        for since in ("12/18/2026", "2026-1-5", "2026-12-18T00:00:00Z", "soon", 20261218):
            rc, _ = self.run_validator({"mod-a": {"9": {"reason": "x", "since": since}}})
            self.assertEqual(rc, 1, repr(since))

    def test_impossible_calendar_date_rejected(self):
        rc, out = self.run_validator({"mod-a": {"9": {"reason": "x", "since": "2026-13-45"}}})
        self.assertEqual(rc, 1)
        self.assertIn("calendar date", out)

    def test_extra_entry_field_rejected(self):
        rc, _ = self.run_validator({"mod-a": {"9": {**issue(), "owner": "me"}}})
        self.assertEqual(rc, 1)

    def test_invalid_json_rejected(self):
        rc, out = self.run_validator(None, raw="{not json")
        self.assertEqual(rc, 1)
        self.assertIn("Invalid JSON", out)

    def test_committed_file_is_valid(self):
        p = subprocess.run([sys.executable, str(VALIDATOR)], capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)


# --------------------------------------------------------------------------- detect_changes


class DetectChangesTests(TempDirCase):
    def red_ledger(self, module_id, major, state="unit-failing", tested_days_ago=2):
        return {"modules": {module_id: {"puppet_majors": {major: {
            "coverage_state": state,
            "unit": {"class": "failure", "tested_at": ts(tested_days_ago)},
        }}}}}

    def detect(self, issues, ledger, *, major="9", run_all=False, upstream=False,
               ids=("mod-a",), raw_issues=None):
        modules = self.write_json("modules.json", modules_doc(*ids))
        ledger_path = self.write_json("ledger.json", ledger)
        out = self.dir / "decisions.json"
        issues_path = self.dir / "known-issues.json"
        if raw_issues is not None:
            issues_path.write_text(raw_issues, encoding="utf-8")
        elif issues is not None:
            issues_path.write_text(json.dumps(issues), encoding="utf-8")
        env = {
            "MODULES_FILE": str(modules), "LEDGER_FILE": str(ledger_path), "OUTPUT_FILE": str(out),
            "KNOWN_ISSUES_FILE": str(issues_path), "PUPPET_MAJOR": major, "EVENT_NAME": "schedule",
        }
        harness = (True, "test harness change") if run_all else (False, None)
        stdout = io.StringIO()
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(detect_changes, "harness_changed", return_value=harness), \
                mock.patch.object(detect_changes, "upstream_changed", return_value=(upstream, None)), \
                contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(detect_changes.main(), 0)
        return json.loads(out.read_text(encoding="utf-8")), stdout.getvalue()

    @staticmethod
    def ids(decisions, key):
        return [item["id"] for item in decisions[key]]

    def test_labeled_red_module_skipped_on_its_major(self):
        d, _ = self.detect({"mod-a": {"9": issue("boom")}}, self.red_ledger("mod-a", "9"))
        self.assertEqual(self.ids(d, "skipped"), ["mod-a"])
        self.assertEqual(self.ids(d, "included"), [])
        skipped = d["skipped"][0]
        self.assertTrue(skipped["known_issue"])
        self.assertIn("known-issue", skipped["reason"])
        self.assertIn("boom", skipped["reason"])

    def test_not_skipped_on_a_different_major(self):
        # Labeled for 9; the 8 run reads the 8 slice, which is red and unlabeled.
        ledger = self.red_ledger("mod-a", "8")
        d, _ = self.detect({"mod-a": {"9": issue()}}, ledger, major="8")
        self.assertEqual(self.ids(d, "included"), ["mod-a"])
        self.assertIn("ledger status", d["included"][0]["reason"])

    def test_included_on_upstream_commit(self):
        d, _ = self.detect({"mod-a": {"9": issue()}}, self.red_ledger("mod-a", "9"), upstream=True)
        self.assertEqual(self.ids(d, "included"), ["mod-a"])
        self.assertIn("upstream", d["included"][0]["reason"])

    def test_included_when_stale(self):
        d, _ = self.detect({"mod-a": {"9": issue()}}, self.red_ledger("mod-a", "9", tested_days_ago=40))
        self.assertEqual(self.ids(d, "included"), ["mod-a"])
        self.assertIn("stale", d["included"][0]["reason"])

    def test_included_when_run_all(self):
        d, _ = self.detect({"mod-a": {"9": issue()}}, self.red_ledger("mod-a", "9"), run_all=True)
        self.assertEqual(self.ids(d, "included"), ["mod-a"])
        self.assertTrue(d["run_all"])

    def test_labeled_never_tested_module_is_included(self):
        d, _ = self.detect({"mod-a": {"9": issue()}}, {"modules": {}})
        self.assertEqual(self.ids(d, "included"), ["mod-a"])

    def test_unlabeled_red_module_still_included(self):
        d, _ = self.detect({}, self.red_ledger("mod-a", "9"))
        self.assertEqual(self.ids(d, "included"), ["mod-a"])
        self.assertIn("ledger status: unit-failing", d["included"][0]["reason"])

    def test_only_labeled_module_is_skipped_among_several(self):
        ledger = self.red_ledger("mod-a", "9")
        ledger["modules"].update(self.red_ledger("mod-b", "9")["modules"])
        d, _ = self.detect({"mod-a": {"9": issue()}}, ledger, ids=("mod-a", "mod-b"))
        self.assertEqual(self.ids(d, "skipped"), ["mod-a"])
        self.assertEqual(self.ids(d, "included"), ["mod-b"])

    def test_labeled_acceptance_failing_module_skipped(self):
        d, _ = self.detect({"mod-a": {"9": issue()}},
                           self.red_ledger("mod-a", "9", state="acceptance-failing"))
        self.assertEqual(self.ids(d, "skipped"), ["mod-a"])

    def test_green_labeled_module_follows_normal_rules(self):
        ledger = {"modules": {"mod-a": {"puppet_majors": {"9": {
            "coverage_state": "unit-only", "unit": {"class": "clean", "tested_at": ts(2)}}}}}}
        d, _ = self.detect({"mod-a": {"9": issue()}}, ledger)
        self.assertEqual(self.ids(d, "skipped"), ["mod-a"])
        self.assertNotIn("known_issue", d["skipped"][0])

    def test_absent_file_means_no_labels(self):
        d, out = self.detect(None, self.red_ledger("mod-a", "9"))
        self.assertEqual(self.ids(d, "included"), ["mod-a"])
        self.assertNotIn("::warning", out)

    def test_malformed_json_fails_safe_and_warns(self):
        d, out = self.detect(None, self.red_ledger("mod-a", "9"), raw_issues="{broken")
        self.assertEqual(self.ids(d, "included"), ["mod-a"])
        self.assertIn("::warning", out)
        self.assertIn("Known issues ignored", out)

    def test_structurally_invalid_file_fails_safe_and_warns(self):
        for raw in ('["mod-a"]', '{"mod-a": {"9": {"since": "2026-12-18"}}}',
                    '{"mod-a": {"9": {"reason": "", "since": "2026-12-18"}}}', '{"mod-a": "9"}'):
            d, out = self.detect(None, self.red_ledger("mod-a", "9"), raw_issues=raw)
            self.assertEqual(self.ids(d, "included"), ["mod-a"], raw)
            self.assertIn("::warning", out, raw)


# --------------------------------------------------------------------------- clear script


class ClearKnownIssuesTests(TempDirCase):
    def slice_(self, unit="clean", acceptance=None):
        s = {"unit": {"class": unit, "tested_at": ts(0)}}
        if acceptance is not None:
            s["acceptance"] = {"targets": acceptance, "class": max(
                acceptance.values(), key=["clean", "warning", "failure"].index) if acceptance else "none"}
        return s

    def run_clear(self, issues, ledger_modules, rows, *, major="9", raw=None):
        issues_path = self.dir / "known-issues.json"
        if raw is not None:
            issues_path.write_text(raw, encoding="utf-8")
        else:
            issues_path.write_text(json.dumps(issues), encoding="utf-8")
        ledger_path = self.write_json("ledger.json", {"modules": ledger_modules})
        root = self.dir / "all-artifacts"
        # Artifact names are matrix-assigned and authoritative for identity
        # (ledger_lib.parse_artifact_name), so name them the way CI does.
        ids = {row["id"] for row in rows} | set(ledger_modules) | set(issues or {})
        modules = self.write_json("modules.json", modules_doc(*sorted(ids)))
        for row in rows:
            suffix = "unit" if row.get("lane", "unit") == "unit" else f"acceptance-{row['acceptance_target']}"
            d = root / f"compatibility-{row['id']}-{suffix}"
            d.mkdir(parents=True, exist_ok=True)
            (d / "module-status.json").write_text(json.dumps(row), encoding="utf-8")
        notes, summary = self.dir / "notes.txt", self.dir / "summary.md"
        env = {"LEDGER_FILE": str(ledger_path), "KNOWN_ISSUES_FILE": str(issues_path), "MODULES_FILE": str(modules),
               "STATUS_ROOT": str(root), "PUPPET_MAJOR": major,
               "CLEARED_NOTES_FILE": str(notes), "GITHUB_STEP_SUMMARY": str(summary)}
        stdout = io.StringIO()
        with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(stdout):
            rc = clear_known_issues.main()
        return rc, issues_path.read_text(encoding="utf-8"), notes, summary, stdout.getvalue()

    @staticmethod
    def row(module_id, major="9", lane="unit", cls="clean"):
        r = {"id": module_id, "puppet_major": major, "lane": lane, "class": cls}
        if lane == "acceptance":
            r["acceptance_target"] = "el9"
        return r

    def ledger_entry(self, slice_, status="none"):
        return {"acceptance_status": status, "puppet_majors": {"9": slice_}}

    def test_clears_on_all_green(self):
        rc, text, notes, summary, out = self.run_clear(
            {"mod-a": {"9": issue("old reason")}, "mod-b": {"9": issue()}},
            {"mod-a": self.ledger_entry(self.slice_()), "mod-b": self.ledger_entry(self.slice_("failure"))},
            [self.row("mod-a"), self.row("mod-b", cls="failure")])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(text), {"mod-b": {"9": issue()}})
        body = notes.read_text(encoding="utf-8")
        self.assertIn("mod-a", body)
        self.assertIn("old reason", body)
        self.assertIn("2026-12-18", body)
        self.assertNotIn("mod-b", body)
        self.assertIn("mod-a", summary.read_text(encoding="utf-8"))
        self.assertIn("mod-a", out)

    def test_keeps_on_red(self):
        issues = {"mod-a": {"9": issue()}}
        _, text, notes, _, _ = self.run_clear(
            issues, {"mod-a": self.ledger_entry(self.slice_("failure"))}, [self.row("mod-a", cls="failure")])
        self.assertEqual(json.loads(text), issues)
        self.assertFalse(notes.exists())

    def test_warning_counts_as_green(self):
        _, text, _, _, _ = self.run_clear(
            {"mod-a": {"9": issue()}}, {"mod-a": self.ledger_entry(self.slice_("warning"))},
            [self.row("mod-a", cls="warning")])
        self.assertEqual(text, "{}\n")

    def test_keeps_when_not_tested_this_run(self):
        # Ledger slice is green (stale history) but no artifact row: it was skipped/untested.
        issues = {"mod-a": {"9": issue()}}
        _, text, _, _, _ = self.run_clear(issues, {"mod-a": self.ledger_entry(self.slice_())}, [])
        self.assertEqual(json.loads(text), issues)

    def test_keeps_when_only_other_majors_row_present(self):
        issues = {"mod-a": {"9": issue()}}
        _, text, _, _, _ = self.run_clear(
            issues, {"mod-a": self.ledger_entry(self.slice_())}, [self.row("mod-a", major="8")])
        self.assertEqual(json.loads(text), issues)

    def test_keeps_when_no_unit_row_this_run(self):
        issues = {"mod-a": {"9": issue()}}
        _, text, _, _, _ = self.run_clear(
            issues, {"mod-a": self.ledger_entry(self.slice_())}, [self.row("mod-a", lane="acceptance")])
        self.assertEqual(json.loads(text), issues)

    def test_only_major_under_test_is_cleared(self):
        _, text, _, _, _ = self.run_clear(
            {"mod-a": {"8": issue("eight"), "9": issue("nine")}},
            {"mod-a": {"acceptance_status": "none", "puppet_majors": {"8": self.slice_("failure"), "9": self.slice_()}}},
            [self.row("mod-a", major="9")])
        self.assertEqual(json.loads(text), {"mod-a": {"8": issue("eight")}})

    def test_other_major_label_untouched_even_if_green(self):
        issues = {"mod-a": {"8": issue("eight")}}
        _, text, _, _, _ = self.run_clear(
            issues, {"mod-a": {"acceptance_status": "none", "puppet_majors": {"8": self.slice_(), "9": self.slice_()}}},
            [self.row("mod-a", major="9")])
        self.assertEqual(json.loads(text), issues)

    def test_never_adds_entries(self):
        issues = {"mod-a": {"9": issue()}}
        _, text, _, _, _ = self.run_clear(
            issues,
            {"mod-a": self.ledger_entry(self.slice_("failure")), "mod-red": self.ledger_entry(self.slice_("failure"))},
            [self.row("mod-a", cls="failure"), self.row("mod-red", cls="failure")])
        self.assertEqual(json.loads(text), issues)

    def test_running_acceptance_must_pass(self):
        issues = {"mod-a": {"9": issue()}, "mod-b": {"9": issue()}, "mod-c": {"9": issue()}}
        ledger = {
            "mod-a": self.ledger_entry(self.slice_("clean", {"el9": "failure"}), "running"),
            "mod-b": self.ledger_entry(self.slice_("clean"), "running"),  # acceptance lane never reported
            "mod-c": self.ledger_entry(self.slice_("clean", {"el9": "warning"}), "running"),
        }
        rows = [self.row(m) for m in ledger] + [self.row("mod-a", lane="acceptance", cls="failure")]
        _, text, _, _, _ = self.run_clear(issues, ledger, rows)
        self.assertEqual(sorted(json.loads(text)), ["mod-a", "mod-b"])

    def test_running_acceptance_with_stale_green_and_no_acceptance_row_this_run_clears(self):
        # Documents CURRENT behavior (Data's MEDIUM finding): only a unit row is required
        # for "tested this run"; acceptance is judged from the ledger slice, which may hold
        # an OLD green acceptance result when no acceptance row arrived this run.
        _, text, _, _, _ = self.run_clear(
            {"mod-a": {"9": issue()}},
            {"mod-a": self.ledger_entry(self.slice_("clean", {"el9": "clean"}), "running")},
            [self.row("mod-a")])  # unit row only; acceptance lane produced nothing
        self.assertEqual(text, "{}\n")

    def test_blocked_acceptance_does_not_prevent_clearing(self):
        _, text, _, _, _ = self.run_clear(
            {"mod-a": {"9": issue()}}, {"mod-a": self.ledger_entry(self.slice_(), "blocked")}, [self.row("mod-a")])
        self.assertEqual(text, "{}\n")

    def test_empty_file_stays_empty_and_is_stable(self):
        rc, text, notes, _, _ = self.run_clear({}, {}, [])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(text), {})
        self.assertFalse(notes.exists())

    def test_output_format_is_stable(self):
        _, text, _, _, _ = self.run_clear(
            {"z-mod": {"9": issue()}, "a-mod": {"9": issue()}, "done": {"9": issue()}},
            {"done": self.ledger_entry(self.slice_())}, [self.row("done")])
        self.assertEqual(text, json.dumps({"a-mod": {"9": issue()}, "z-mod": {"9": issue()}},
                                          indent=2, sort_keys=True) + "\n")

    def test_malformed_file_is_left_untouched(self):
        raw = '{"mod-a": {"9": {"since": "2026-12-18"}}}'
        rc, text, _, _, out = self.run_clear(None, {"mod-a": self.ledger_entry(self.slice_())},
                                             [self.row("mod-a")], raw=raw)
        self.assertEqual(rc, 0)
        self.assertEqual(text, raw)
        self.assertIn("::warning", out)

    def test_absent_file_is_a_noop(self):
        env = {"KNOWN_ISSUES_FILE": str(self.dir / "missing.json"), "PUPPET_MAJOR": "9"}
        with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(clear_known_issues.main(), 0)
        self.assertFalse((self.dir / "missing.json").exists())


# --------------------------------------------------------------------------- dashboard


class DashboardTests(TempDirCase):
    def render(self, issues):
        modules = self.write_json("modules.json", modules_doc("mod-a"))
        ledger = self.write_json("ledger.json", {"schema_version": 3, "modules": {"mod-a": {
            "repo": "https://github.com/example/mod-a", "disposition": "active",
            "acceptance_status": "none", "puppet_majors": {
                "8": {"coverage_state": "unit-only", "unit": {"class": "clean", "tested_at": ts(1)}},
                "9": {"coverage_state": "unit-failing", "unit": {"class": "failure", "tested_at": ts(1)}},
            }}}})
        issues_path = self.dir / "known-issues.json"
        if issues is not None:
            issues_path.write_text(json.dumps(issues), encoding="utf-8")
        env = {**os.environ, "LEDGER_FILE": str(ledger), "MODULES_FILE": str(modules),
               "STATUS_FILE": str(self.dir / "STATUS.md"), "KNOWN_COMPATIBLE_FILE": str(self.dir / "KC.md"),
               "KNOWN_INCOMPATIBLE_FILE": str(self.dir / "none.md"), "KNOWN_ISSUES_FILE": str(issues_path)}
        p = subprocess.run([sys.executable, str(RENDER)], env=env, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        return (self.dir / "STATUS.md").read_text(encoding="utf-8"), (self.dir / "KC.md").read_text(encoding="utf-8")

    def test_known_issue_is_annotated_with_reason(self):
        status, _ = self.render({"mod-a": {"9": issue("pipe | in reason")}})
        self.assertIn("🏷️", status)
        self.assertIn("## Known Issues", status)
        self.assertIn("| mod-a | 9 | 2026-12-18 | pipe \\| in reason |", status)

    def test_no_labels_no_annotation_and_compat_list_unchanged(self):
        status_without, kc_without = self.render(None)
        self.assertNotIn("## Known Issues", status_without)
        status_with, kc_with = self.render({"mod-a": {"9": issue()}})
        self.assertEqual(kc_with, kc_without)  # KNOWN_COMPATIBLE logic untouched by labels


# --------------------------------------------------------------------------- CI wiring


class WiringTests(unittest.TestCase):
    @staticmethod
    def steps(path):
        return yaml.safe_load(path.read_text(encoding="utf-8"))["runs"]["steps"]

    def test_publish_clears_right_after_ledger_update_under_real_run_guard(self):
        steps = self.steps(PUBLISH_ACTION)
        names = [s.get("name") for s in steps]
        i = names.index("Update status ledger")
        self.assertEqual(names[i + 1], "Clear known issues")
        clear = steps[i + 1]
        self.assertIn("inputs.modules-json == ''", clear["if"])
        self.assertIn("steps.ledger.outcome == 'success'", clear["if"])
        self.assertEqual(steps[i]["id"], "ledger")
        self.assertEqual(clear["env"]["PUPPET_MAJOR"], "${{ inputs.puppet-major }}")
        self.assertIn("clear_known_issues.py", clear["run"])

    def test_publish_commits_known_issues_file(self):
        commit = next(s for s in self.steps(PUBLISH_ACTION) if s.get("name", "").startswith("Commit status"))
        self.assertIn("config/known-issues.json", commit["run"])
        self.assertIn(".tmp-known-issues-cleared.txt", commit["run"])
        self.assertIn("modules-json == ''", commit["if"])

    def test_callers_pass_their_own_major_to_publish(self):
        for major, path in WORKFLOWS.items():
            wf = yaml.safe_load(path.read_text(encoding="utf-8"))
            uses = [s for job in wf["jobs"].values() for s in job.get("steps", [])
                    if s.get("uses") == "./.github/actions/publish-compatibility-results"]
            self.assertEqual(len(uses), 1, path.name)
            self.assertEqual(uses[0]["with"]["puppet-major"], major, path.name)

    def test_prepare_validates_known_issues_without_blocking_and_passes_file_to_detect(self):
        steps = self.steps(PREPARE_ACTION)
        validate = next(s for s in steps if s.get("name") == "Validate known issues config")
        self.assertTrue(validate["continue-on-error"])
        self.assertIn("validate_known_issues.py", validate["run"])
        detect = next(s for s in steps if s.get("id") == "detect")
        self.assertEqual(detect["env"]["KNOWN_ISSUES_FILE"], "config/known-issues.json")


if __name__ == "__main__":
    unittest.main()
