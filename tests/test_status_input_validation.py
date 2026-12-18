"""Tests for the untrusted-status-data trust boundary.

module-status.json files come out of CI jobs that run untrusted module code, and
the publish job that consumes them can push to main. These tests pin down that a
hostile module cannot forge another module's status, poison the ledger, inject
markdown into the generated dashboards, or crash the renderers.
"""
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS))
import ledger_lib as ll  # noqa: E402
import render_status_dashboard as rsd  # noqa: E402

NOW = datetime.datetime(2026, 12, 18, 12, 0, 0, tzinfo=datetime.timezone.utc)
FRESH = "2026-12-18T11:00:00Z"
PROFILES = ROOT / "profiles" / "puppet_profiles.json"


def good_row(module_id="mod-a", lane="unit", target="", **over):
    row = {
        "id": module_id,
        "lane": lane,
        "acceptance_target": target or ("unit" if lane == "unit" else ""),
        "class": "clean",
        "compatibility_state": "compatible",
        "metadata_status": "supported",
        "dependency_status": "none",
        "documentation_status": "none",
        "profile": "8-latest-maintained",
        "puppet_core_version": "8.22.4",
        "puppet_major": "8",
        "tested_at": FRESH,
        "message": "state=compatible",
    }
    row.update(over)
    return row


class Collector:
    """Collects rejection reports instead of printing annotations."""

    def __init__(self):
        self.reports = []

    def __call__(self, title, message):
        self.reports.append((title, message))


def write_artifact(root, name, row, subpath=""):
    directory = Path(root, name, subpath)
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "module-status.json").write_text(json.dumps(row))
    return directory


def collect(root, **kw):
    report = Collector()
    kw.setdefault("now", NOW)
    kw.setdefault("valid_majors", {"8", "9"})
    rows = ll.collect_status_rows(str(root), report=report, **kw)
    return rows, report.reports


class ArtifactIdentityTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = self._tmp.name
        self.addCleanup(self._tmp.cleanup)

    def test_valid_unit_and_acceptance_rows_accepted(self):
        write_artifact(self.root, "compatibility-mod-a-unit", good_row())
        write_artifact(self.root, "compatibility-mod-a-acceptance-el9",
                       good_row(lane="acceptance", target="el9"))
        rows, reports = collect(self.root)
        self.assertEqual(reports, [])
        self.assertEqual(sorted((r["id"], r["lane"], r["acceptance_target"]) for r in rows),
                         [("mod-a", "acceptance", "el9"), ("mod-a", "unit", "")])

    def test_nested_status_file_is_never_read(self):
        # Module code can write anywhere under its output dir; only the top level counts.
        write_artifact(self.root, "compatibility-mod-a-unit", good_row(), subpath="x/y")
        rows, reports = collect(self.root)
        self.assertEqual(rows, [])
        self.assertEqual(reports, [])

    def test_nested_forgery_alongside_genuine_top_level_row(self):
        write_artifact(self.root, "compatibility-mod-a-unit", good_row())
        write_artifact(self.root, "compatibility-mod-a-unit",
                       good_row(module_id="mod-b", **{"class": "failure"}), subpath="o/mod-b")
        rows, _ = collect(self.root)
        self.assertEqual([(r["id"], r["class"]) for r in rows], [("mod-a", "clean")])

    def test_id_mismatch_rejected_not_published(self):
        write_artifact(self.root, "compatibility-mod-a-unit", good_row(module_id="mod-b"))
        rows, reports = collect(self.root)
        self.assertEqual(rows, [])
        self.assertEqual(len(reports), 1)
        self.assertIn("does not match artifact id", reports[0][1])

    def test_lane_mismatch_rejected(self):
        write_artifact(self.root, "compatibility-mod-a-unit", good_row(lane="acceptance", target="el9"))
        rows, reports = collect(self.root)
        self.assertEqual(rows, [])
        self.assertIn("lane", reports[0][1])

    def test_acceptance_target_mismatch_rejected(self):
        write_artifact(self.root, "compatibility-mod-a-acceptance-el9",
                       good_row(lane="acceptance", target="el9-systemd"))
        rows, reports = collect(self.root)
        self.assertEqual(rows, [])
        self.assertIn("acceptance_target", reports[0][1])

    def test_id_comes_from_artifact_name_even_for_dotted_ids(self):
        write_artifact(self.root, "compatibility-voxpupuli.foo_bar-1-unit", good_row(module_id="voxpupuli.foo_bar-1"))
        rows, _ = collect(self.root)
        self.assertEqual(rows[0]["id"], "voxpupuli.foo_bar-1")

    def test_unrecognised_artifact_names_ignored(self):
        write_artifact(self.root, "change-decisions", good_row())
        write_artifact(self.root, "compatibility-mod-a-banana", good_row())
        write_artifact(self.root, "compatibility-bad;evil`id`-unit", good_row(module_id="bad;evil`id`"))
        write_artifact(self.root, "compatibility-bad id-unit", good_row(module_id="bad id"))
        rows, _ = collect(self.root)
        self.assertEqual(rows, [])

    def test_diagnostics_artifacts_ignored(self):
        write_artifact(self.root, "compatibility-mod-a-acceptance-el9-diagnostics",
                       good_row(lane="acceptance", target="el9"))
        rows, reports = collect(self.root)
        self.assertEqual((rows, reports), ([], []))

    def test_ambiguous_name_resolved_by_known_ids_else_rejected(self):
        name = "compatibility-foo-acceptance-bar-acceptance-el9"
        write_artifact(self.root, name, good_row(module_id="foo-acceptance-bar", lane="acceptance", target="el9"))
        rows, reports = collect(self.root)  # no known ids: two valid splits -> refuse to guess
        self.assertEqual(rows, [])
        self.assertEqual(len(reports), 1)
        rows, reports = collect(self.root, known_ids={"foo-acceptance-bar"})
        self.assertEqual([r["id"] for r in rows], ["foo-acceptance-bar"])

    def test_symlinked_status_file_and_directory_ignored(self):
        target = Path(self.root, "elsewhere.json")
        target.write_text(json.dumps(good_row()))
        directory = Path(self.root, "compatibility-mod-a-unit")
        directory.mkdir()
        try:
            os.symlink(target, directory / "module-status.json")
        except (OSError, NotImplementedError):
            self.skipTest("symlinks unavailable")
        rows, reports = collect(self.root)
        self.assertEqual(rows, [])
        self.assertEqual(len(reports), 1)

    def test_oversized_and_malformed_files_rejected_without_raising(self):
        directory = Path(self.root, "compatibility-mod-a-unit")
        directory.mkdir()
        (directory / "module-status.json").write_text("x" * (ll.MAX_STATUS_FILE_BYTES + 1))
        rows, reports = collect(self.root)
        self.assertEqual((rows, len(reports)), ([], 1))
        (directory / "module-status.json").write_text("{not json")
        rows, reports = collect(self.root)
        self.assertEqual((rows, len(reports)), ([], 1))
        (directory / "module-status.json").write_text("[" * 100000)
        rows, reports = collect(self.root)
        self.assertEqual((rows, len(reports)), ([], 1))
        (directory / "module-status.json").write_text("[1, 2]")
        rows, reports = collect(self.root)
        self.assertEqual((rows, len(reports)), ([], 1))


class FieldValidationTests(unittest.TestCase):
    IDENT = ("mod-a", "unit", "")

    def check(self, **over):
        return ll.validate_status_row(good_row(**over), self.IDENT, NOW, {"8", "9"})

    def test_good_row_roundtrips(self):
        row, reason = self.check()
        self.assertIsNone(reason)
        self.assertEqual((row["class"], row["puppet_major"], row["puppet_core_version"], row["tested_at"]),
                         ("clean", "8", "8.22.4", FRESH))

    def test_bad_class_rejected(self):
        for bad in ("pass", "CLEAN", "", None, 1, ["clean"], "clean\n"):
            _, reason = self.check(**{"class": bad})
            self.assertIsNotNone(reason, bad)

    def test_all_real_classes_accepted(self):
        for good in ("clean", "warning", "failure"):
            self.assertIsNone(self.check(**{"class": good})[1])

    def test_bad_major_rejected(self):
        for bad in ("x", "-1", "0", "100", "8.0", "7", True, 8.5, ["8"], {"a": 1}, "8 "):
            row, reason = self.check(puppet_major=bad)
            if bad == "8 ":  # surrounding whitespace is stripped, not an attack
                self.assertIsNone(reason)
                continue
            self.assertIsNotNone(reason, repr(bad))

    def test_major_defaults_and_normalises(self):
        self.assertEqual(self.check(puppet_major="")[0]["puppet_major"], "8")
        self.assertEqual(self.check(puppet_major=9)[0]["puppet_major"], "9")
        self.assertEqual(self.check(puppet_major="09")[0]["puppet_major"], "9")

    def test_major_without_profiles_falls_back_to_range(self):
        row, reason = ll.validate_status_row(good_row(puppet_major="12"), self.IDENT, NOW, None)
        self.assertIsNone(reason)
        self.assertIsNotNone(ll.validate_status_row(good_row(puppet_major="x"), self.IDENT, NOW, None)[1])

    def test_bad_version_rejected(self):
        for bad in ("8", "8.22", "latest", "8.22.4\n| evil |", "[x](http://e)", "8.22.4 ", "<b>8.1.1</b>",
                    "8.22.4" + "-a" * 10, 8, ["8.22.4"]):
            self.assertIsNotNone(self.check(puppet_core_version=bad)[1], repr(bad))

    def test_good_versions_accepted(self):
        for good in ("8.22.4", "9.0.0", "9.0.0-rc.1", "unknown", ""):
            self.assertIsNone(self.check(puppet_core_version=good)[1], good)

    def test_future_tested_at_rejected(self):
        self.assertIsNotNone(self.check(tested_at="2099-01-01T00:00:00Z")[1])
        self.assertIsNotNone(self.check(tested_at="2026-12-18T12:30:00Z")[1])

    def test_small_clock_skew_tolerated(self):
        self.assertIsNone(self.check(tested_at="2026-12-18T12:03:00Z")[1])

    def test_ancient_tested_at_rejected(self):
        self.assertIsNotNone(self.check(tested_at="1970-01-01T00:00:00Z")[1])
        self.assertIsNotNone(self.check(tested_at="2025-01-01T00:00:00Z")[1])

    def test_unparseable_tested_at_rejected(self):
        for bad in ("yesterday", "2026-13-45T00:00:00Z", 12345, ["x"], "9999-12-31T23:59:59-23:59", "x" * 100):
            self.assertIsNotNone(self.check(tested_at=bad)[1], repr(bad))

    def test_tested_at_normalised_to_utc_z(self):
        row, reason = self.check(tested_at="2026-12-18T06:00:00-05:00")
        self.assertIsNone(reason)
        self.assertEqual(row["tested_at"], "2026-12-18T11:00:00Z")
        row, _ = self.check(tested_at="2026-12-18T11:00:00.123456Z")
        self.assertEqual(row["tested_at"], "2026-12-18T11:00:00Z")

    def test_missing_tested_at_defaults_to_now(self):
        row, reason = self.check(tested_at="")
        self.assertIsNone(reason)
        self.assertEqual(row["tested_at"], "2026-12-18T12:00:00Z")

    def test_markdown_in_free_fields_is_neutralised(self):
        row, reason = self.check(message="[click](http://evil) <img src=x>\n| a | b |",
                                 compatibility_state="[x](http://evil)", metadata_status="<b>")
        self.assertIsNone(reason)
        self.assertEqual(row["compatibility_state"], "unknown")
        self.assertEqual(row["metadata_status"], "unknown")
        self.assertNotIn("\n", row["message"])
        escaped = ll.md_escape(row["message"])
        self.assertNotIn("[click]", escaped)
        self.assertIsNone(re.search(r"(?<!\\)[<>|\[\]()]", escaped))

    def test_extra_keys_are_not_carried_through(self):
        row, _ = self.check(evil={"a": 1}, repo="https://evil.example")
        self.assertNotIn("evil", row)
        self.assertNotIn("repo", row)

    def test_non_dict_rejected(self):
        for bad in (None, [], "x", 3):
            self.assertIsNotNone(ll.validate_status_row(bad, self.IDENT, NOW, None)[1])


class MarkdownEscapeTests(unittest.TestCase):
    def test_noop_for_valid_data(self):
        for value in ("puppet-elasticsearch", "voxpupuli.foo_bar", "8.22.4", "9.0.0-rc.1", "el9-systemd"):
            self.assertEqual(ll.md_escape(value), value)

    def test_neutralises_links_html_tables_and_newlines(self):
        out = ll.md_escape("[x](http://e)<script>|\n# h `c` *b* ![i](u)")
        for fragment in ("[x](", "<script>", "|\n", "![", "`c`"):
            self.assertNotIn(fragment, out)
        self.assertNotIn("\n", out)
        for char in "[]()<>|`*!":
            self.assertTrue(all(out[i - 1] == "\\" for i, c in enumerate(out) if c == char and i > 0), char)


def poisoned_ledger():
    good_unit = {"class": "clean", "compatibility_state": "compatible", "tested_at": FRESH,
                 "last_run_id": "1", "last_harness_sha": "abc1234"}
    return {
        "schema_version": 3,
        "modules": {
            "good": {"repo": "https://github.com/o/good", "ref": "main", "disposition": "active",
                     "deprecated": False, "acceptance_status": "none", "acceptance_configured": False,
                     "puppet_majors": {"8": {"puppet_core_version": "8.22.4", "unit": good_unit,
                                              "validated_versions": {"8.22.4": FRESH}}}},
            "bad](http://evil.example)": {"disposition": "active", "puppet_majors": {}},
            "[evil](http://evil.example)": {"disposition": "active"},
            "majorx": {"repo": "https://github.com/o/majorx", "disposition": "active",
                       "puppet_majors": {"x": {"unit": good_unit}, "8": {"unit": good_unit}, "-1": {}, "9.5": {},
                                         "9": "nope"}},
            "badrepo": {"repo": "javascript:alert(1)", "disposition": "active",
                        "puppet_majors": {"8": {"unit": good_unit}}},
            "badclass": {"disposition": "active", "puppet_majors": {"8": {"unit": {"class": "pwned"}}}},
            "future": {"repo": "https://github.com/o/future", "disposition": "active",
                       "puppet_majors": {"8": {"unit": dict(good_unit, tested_at="2099-01-01T00:00:00Z")}}},
            "badversion": {"repo": "https://github.com/o/badversion", "disposition": "active", "acceptance_status": "none",
                           "puppet_majors": {"8": {"puppet_core_version": "[a](http://e)", "unit": good_unit,
                                                    "validated_versions": {"[a](http://e)": FRESH, "8.1.1": "nope",
                                                                           "9.0.0-rc.1": FRESH, "9.0.1": FRESH}}}},
            "badtargets": {"repo": "https://github.com/o/badtargets", "disposition": "active",
                           "acceptance_status": "running",
                           "puppet_majors": {"8": {"unit": good_unit, "acceptance": {
                               "targets": {"el9": "clean", "[x](http://e)": "clean", "ubuntu": "weird"},
                               "class": "clean"}}}},
            "notadict": "oops",
            "weird_disp": {"disposition": "<b>x</b>"},
        },
    }


class LedgerSanitizerTests(unittest.TestCase):
    def sanitize(self, modules):
        report = Collector()
        return ll.sanitize_ledger_modules(modules, now=NOW, report=report), report.reports

    def test_real_ledger_is_unchanged(self):
        ledger = json.loads((ROOT / "status" / "ledger.json").read_text())
        report = Collector()
        clean = ll.sanitize_ledger_modules(ledger["modules"], report=report)  # real clock
        self.assertEqual(report.reports, [])
        self.assertEqual(clean, ledger["modules"])

    def test_poisoned_ledger_is_cleaned(self):
        clean, reports = self.sanitize(poisoned_ledger()["modules"])
        self.assertTrue(reports)
        self.assertEqual(set(clean), {"good", "majorx", "badrepo", "badclass", "future", "badversion",
                                      "badtargets", "weird_disp"})
        self.assertEqual(set(clean["majorx"]["puppet_majors"]), {"8"})
        self.assertNotIn("repo", clean["badrepo"])
        self.assertNotIn("unit", clean["badclass"]["puppet_majors"]["8"])
        self.assertNotIn("tested_at", clean["future"]["puppet_majors"]["8"]["unit"])
        slice_ = clean["badversion"]["puppet_majors"]["8"]
        self.assertNotIn("puppet_core_version", slice_)
        self.assertEqual(set(slice_["validated_versions"]), {"9.0.0-rc.1", "9.0.1"})
        self.assertEqual(clean["badtargets"]["puppet_majors"]["8"]["acceptance"]["targets"], {"el9": "clean"})
        self.assertNotIn("disposition", clean["weird_disp"])

    def test_sanitize_is_idempotent(self):
        once, _ = self.sanitize(poisoned_ledger()["modules"])
        twice, reports = self.sanitize(once)
        self.assertEqual(once, twice)
        self.assertEqual(reports, [])

    def test_non_dict_modules(self):
        for bad in ([], "x", 3):
            clean, reports = self.sanitize(bad)
            self.assertEqual(clean, {})
            self.assertTrue(reports)


class RendererRobustnessTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)
        modules = [{"repo": f"https://github.com/o/{name}", "id": name,
                    "acceptance": {"enabled": False, "status": "none"}}
                   for name in ("good", "majorx", "badversion", "future")]
        (self.dir / "modules.json").write_text(json.dumps({"modules": modules}))

    def render(self, ledger):
        (self.dir / "ledger.json").write_text(json.dumps(ledger) if not isinstance(ledger, str) else ledger)
        env = dict(os.environ,
                   LEDGER_FILE=str(self.dir / "ledger.json"),
                   MODULES_FILE=str(self.dir / "modules.json"),
                   STATUS_FILE=str(self.dir / "STATUS.md"),
                   KNOWN_COMPATIBLE_FILE=str(self.dir / "KNOWN_COMPATIBLE.md"),
                   KNOWN_INCOMPATIBLE_FILE=str(self.dir / "none.md"))
        return subprocess.run([sys.executable, "-I", str(SCRIPTS / "render_status_dashboard.py")],
                              capture_output=True, text=True, env=env, cwd=str(self.dir))

    def outputs(self):
        return ((self.dir / "STATUS.md").read_text(encoding="utf-8"),
                (self.dir / "KNOWN_COMPATIBLE.md").read_text(encoding="utf-8"))

    def test_poisoned_ledger_renders_without_crashing_or_injecting(self):
        result = self.render(poisoned_ledger())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        status, compatible = self.outputs()
        for text in (status, compatible):
            self.assertNotIn("evil.example", text)
            self.assertNotIn("javascript:", text)
            self.assertNotIn("2099", text)
            self.assertNotIn("<b>", text)
        self.assertIn("[good](https://github.com/o/good)", status)
        self.assertIn("### Puppet 8", status)
        self.assertNotIn("Puppet x", status)

    def test_poisoned_major_does_not_break_sorted_discovery(self):
        # The original failure: sorted(found, key=int) raised on puppet_major "x".
        ledger = {"modules": {"m": {"disposition": "active", "puppet_majors": {"x": {}, "9": {}}}}}
        result = self.render(ledger)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("### Puppet 9", self.outputs()[0])

    def test_discover_majors_ignores_non_numeric(self):
        self.assertEqual(rsd.discover_majors({"a": {"puppet_majors": {"x": {}, "9": {}}}}), ["8", "9"])

    def test_version_sort_handles_prerelease_mix(self):
        self.assertEqual(rsd.validated_versions_cell({"validated_versions": {"9.0.1": "t", "9.0.0-rc.1": "t", "8.1.1": "t"}}),
                         "8.1.1, 9.0.0-rc.1, 9.0.1")

    def test_unreadable_ledger_fails_cleanly(self):
        result = self.render("{not json")
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("Traceback", result.stderr)

    def test_future_dated_ledger_entry_is_not_rendered_as_tested(self):
        ledger = poisoned_ledger()
        result = self.render(ledger)
        self.assertEqual(result.returncode, 0)
        status, _ = self.outputs()
        self.assertNotIn("2099", status)


class EndToEndPublishTests(unittest.TestCase):
    """update_ledger.py + summarize_module_statuses.py against a forged artifact tree."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)
        modules = [{"repo": f"https://github.com/o/{name}", "id": name,
                    "acceptance": {"enabled": False, "status": "none"}} for name in ("mod-a", "mod-b")]
        (self.dir / "modules.json").write_text(json.dumps({"modules": modules}))
        self.root = self.dir / "all-artifacts"
        self.root.mkdir()
        self.now = datetime.datetime.now(datetime.timezone.utc)
        self.fresh = (self.now - datetime.timedelta(minutes=10)).strftime("%Y-%m-%dT%H:%M:%SZ")

    def env(self, **extra):
        return dict(os.environ, STATUS_ROOT=str(self.root), LEDGER_FILE=str(self.dir / "ledger.json"),
                    MODULES_FILE=str(self.dir / "modules.json"), PROFILES_FILE=str(PROFILES),
                    KNOWN_INCOMPATIBLE_FILE=str(self.dir / "ki.md"), KNOWN_DEPRECATED_FILE=str(self.dir / "kd.md"),
                    GITHUB_STEP_SUMMARY=str(self.dir / "summary.md"), **extra)

    def run_script(self, name):
        return subprocess.run([sys.executable, "-I", str(SCRIPTS / name)], capture_output=True, text=True,
                              env=self.env(), cwd=str(self.dir))

    def test_forged_rows_never_reach_the_ledger(self):
        # mod-a's job is hostile. Its genuine row is legitimate; everything else it plants is forged.
        write_artifact(self.root, "compatibility-mod-a-unit", good_row("mod-a", tested_at=self.fresh))
        write_artifact(self.root, "compatibility-mod-a-unit",
                       good_row("mod-b", **{"class": "failure"}, tested_at=self.fresh), subpath="o/mod-b")
        # Top-level forgeries targeting another module / poisoning fields.
        write_artifact(self.root, "compatibility-mod-b-unit",
                       good_row("mod-a", puppet_major="x", tested_at="2099-01-01T00:00:00Z"))
        update = self.run_script("update_ledger.py")
        self.assertEqual(update.returncode, 0, update.stdout + update.stderr)
        ledger = json.loads((self.dir / "ledger.json").read_text())
        mods = ledger["modules"]
        self.assertEqual(mods["mod-a"]["puppet_majors"]["8"]["unit"]["class"], "clean")
        self.assertNotIn("unit", mods["mod-b"].get("puppet_majors", {}).get("8", {}))
        self.assertNotIn("2099", json.dumps(ledger))
        self.assertNotIn("x", mods["mod-a"]["puppet_majors"])
        self.assertIn("::warning", update.stdout)

        # The resulting ledger renders cleanly.
        env = self.env(STATUS_FILE=str(self.dir / "S.md"), KNOWN_COMPATIBLE_FILE=str(self.dir / "K.md"))
        render = subprocess.run([sys.executable, "-I", str(SCRIPTS / "render_status_dashboard.py")],
                                capture_output=True, text=True, env=env, cwd=str(self.dir))
        self.assertEqual(render.returncode, 0, render.stdout + render.stderr)

    def test_existing_poisoned_ledger_is_healed_on_update(self):
        (self.dir / "ledger.json").write_text(json.dumps(
            dict(poisoned_ledger(), schema_version=3)))
        write_artifact(self.root, "compatibility-mod-a-unit", good_row("mod-a", tested_at=self.fresh))
        update = self.run_script("update_ledger.py")
        self.assertEqual(update.returncode, 0, update.stdout + update.stderr)
        text = (self.dir / "ledger.json").read_text()
        for fragment in ("evil.example", "2099", "javascript:", '"x"', "pwned"):
            self.assertNotIn(fragment, text)

    def test_summary_ignores_forged_rows_and_escapes_messages(self):
        write_artifact(self.root, "compatibility-mod-a-unit",
                       good_row("mod-a", message="[pwn](http://evil.example) <img src=x>", tested_at=self.fresh))
        write_artifact(self.root, "compatibility-mod-b-unit",
                       good_row("mod-a", **{"class": "failure"}, tested_at=self.fresh))
        write_artifact(self.root, "compatibility-mod-b-unit", good_row("mod-b"), subpath="deep")
        # No failure-class row survives, so exit code 0 even though a forged failure was planted.
        summary = self.run_script("summarize_module_statuses.py")
        self.assertEqual(summary.returncode, 0, summary.stdout + summary.stderr)
        text = (self.dir / "summary.md").read_text()
        self.assertIn("| mod-a | clean |", text)
        self.assertNotIn("mod-b", text.replace("compatibility-mod-b-unit", ""))
        self.assertNotIn("[pwn](", text)
        self.assertNotIn("<img", text)

    def test_summary_survives_total_garbage(self):
        write_artifact(self.root, "compatibility-mod-a-unit", "just a string")
        write_artifact(self.root, "compatibility-mod-b-unit", {"id": "mod-b"})
        summary = self.run_script("summarize_module_statuses.py")
        self.assertEqual(summary.returncode, 0, summary.stdout + summary.stderr)
        self.assertNotIn("Traceback", summary.stderr)


class DetectChangesTests(unittest.TestCase):
    def test_future_tested_at_cannot_pin_a_module_as_fresh(self):
        import detect_changes as dc
        modules = {"m": {"disposition": "active", "puppet_majors": {"8": {
            "coverage_state": "unit-only",
            "unit": {"class": "clean", "tested_at": "2099-01-01T00:00:00Z"}}}}}
        clean = ll.sanitize_ledger_modules(modules, now=NOW, report=Collector())
        self.assertIsNone(dc.last_tested(dc.major_slice(clean["m"], "8")))


if __name__ == "__main__":
    unittest.main()
