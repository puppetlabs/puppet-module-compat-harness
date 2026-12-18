"""Auto-clear known-issue labels for modules that went green (never adds labels).

Runs in the publish action right after update_ledger.py, for real runs only. See
docs/lean-testing-and-status-ledger-design.md ("Known issues").

For the Puppet major under test (PUPPET_MAJOR), the entry
`known-issues[module_id][major]` is removed only when ALL hold:
  - the module was actually tested THIS run on that major (a unit row for it is
    present in this run's artifacts under STATUS_ROOT), and
  - in the freshly updated ledger slice `puppet_majors[major]`, unit passed and —
    when the module's acceptance disposition is 'running' — acceptance passed
    (warning-class counts as pass, exactly as ledger_lib.is_pass).
Skipped / untested / red / inconclusive modules are never cleared, other majors'
entries are never touched, and entries are never added: a human decides what to
label (by PR, with a reason).

The file is rewritten as indent=2, sorted keys, trailing newline ("{}\\n" when
empty), then re-checked structurally. A module id with no remaining majors is
dropped.

Environment:
  LEDGER_FILE          status/ledger.json
  KNOWN_ISSUES_FILE    config/known-issues.json (absent = nothing to do)
  STATUS_ROOT          all-artifacts (this run's module-status.json rows)
  PUPPET_MAJOR         Puppet major under test (default '8')
  CLEARED_NOTES_FILE   optional; if set and anything was cleared, the cleared
                       modules + old reasons are written here (used as the
                       commit message body)
  GITHUB_STEP_SUMMARY  optional; a "Known issues cleared" section is appended
"""

import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ledger_lib import (  # noqa: E402
    acceptance_passed,
    acceptance_status,
    collect_status_rows,
    known_issues_shape_errors,
    load_known_majors,
    load_modules_config,
    unit_passed,
)
from update_ledger import DEFAULT_MAJOR  # noqa: E402


def tested_unit_ids(rows, major):
    """Module ids that produced a unit-lane row for `major` in this run."""
    return {
        row['id']
        for row in rows
        if str(row.get('puppet_major') or DEFAULT_MAJOR) == major and row.get('lane', 'unit') == 'unit'
    }


def is_green_on(entry, major):
    slice_ = (entry or {}).get('puppet_majors', {}).get(major, {})
    if not unit_passed(slice_):
        return False
    if acceptance_status(entry) == 'running':
        return acceptance_passed(slice_)
    return True


def clear_green(issues, ledger_modules, tested_ids, major):
    """Mutate `issues`, dropping green+tested entries for `major`. Return the
    list of (module_id, old_entry) that were cleared."""
    cleared = []
    for module_id in sorted(issues):
        entry = issues[module_id].get(major)
        if entry is None or module_id not in tested_ids:
            continue
        if is_green_on(ledger_modules.get(module_id), major):
            cleared.append((module_id, entry))
            del issues[module_id][major]
            if not issues[module_id]:
                del issues[module_id]
    return cleared


def dump(issues):
    return json.dumps(issues, indent=2, sort_keys=True, ensure_ascii=False) + '\n'


def main():
    ledger_file = os.environ.get('LEDGER_FILE', 'status/ledger.json')
    issues_file = os.environ.get('KNOWN_ISSUES_FILE', 'config/known-issues.json')
    modules_file = os.environ.get('MODULES_FILE', 'config/modules.json')
    status_root = os.environ.get('STATUS_ROOT', 'all-artifacts')
    major = os.environ.get('PUPPET_MAJOR', '').strip() or DEFAULT_MAJOR

    if not os.path.exists(issues_file):
        print(f'No {issues_file}; no known issues to clear.')
        return 0
    with open(issues_file, 'r', encoding='utf-8') as handle:
        issues = json.load(handle)
    errors = known_issues_shape_errors(issues)
    if errors:
        # Never rewrite a file we cannot parse; leave it for a human, loudly.
        print(f"::warning title=Known issues not cleared::{issues_file} is malformed: {'; '.join(errors)}")
        return 0

    with open(ledger_file, 'r', encoding='utf-8') as handle:
        ledger_modules = json.load(handle).get('modules', {})

    # Same validated, artifact-scoped collection update_ledger.py uses (untrusted module-status.json).
    rows = collect_status_rows(status_root, known_ids=set(load_modules_config(modules_file)), valid_majors=load_known_majors())
    cleared = clear_green(issues, ledger_modules, tested_unit_ids(rows, major), major)
    if not cleared:
        print(f'Known issues (Puppet {major}): nothing to clear.')
        return 0

    text = dump(issues)
    if known_issues_shape_errors(json.loads(text)):  # defensive re-check of what we are about to write
        print(f'::error title=Known issues::refusing to write an invalid {issues_file}')
        return 1
    with open(issues_file, 'w', encoding='utf-8', newline='\n') as handle:
        handle.write(text)

    lines = [
        f"- {module_id} (Puppet {major}, since {entry.get('since', '?')}): {entry['reason']}"
        for module_id, entry in cleared
    ]
    print(f'Known issues cleared on Puppet {major} (module went green):')
    print('\n'.join(lines))

    notes_file = os.environ.get('CLEARED_NOTES_FILE')
    if notes_file:
        with open(notes_file, 'w', encoding='utf-8', newline='\n') as handle:
            handle.write(f'Cleared known issues (Puppet {major}) - module went green:\n')
            handle.write('\n'.join(lines) + '\n')
    summary_file = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary_file:
        with open(summary_file, 'a', encoding='utf-8') as handle:
            handle.write(f'\n## Known issues cleared (Puppet {major})\n\n')
            handle.write('These modules went green, so their known-issue label was removed '
                         'from `config/known-issues.json`:\n\n')
            handle.write('\n'.join(lines) + '\n')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
