import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ledger_lib import (  # noqa: E402
    collect_status_rows,
    load_known_majors,
    md_escape,
)


def escape_annotation(value: str) -> str:
    return value.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A')


def emit(level: str, title: str, message: str) -> None:
    print(f"::{level} title={escape_annotation(title)}::{escape_annotation(message)}")


def load_skip_manifest():
    path = os.environ.get('SKIP_MANIFEST', '')
    if not path or not os.path.exists(path):
        return None
    try:
        with open(path, 'r', encoding='utf-8') as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def write_run_mode(summary, manifest) -> None:
    """Write the lean/full run-mode line plus the collapsed skip table."""
    skipped = manifest.get('skipped', [])
    included = manifest.get('included', [])
    known = [row for row in skipped if row.get('known_issue')]
    if manifest.get('run_all'):
        summary.write(f"**Run mode:** full — {manifest.get('run_all_reason', 'run_all')}\n\n")
    else:
        known_note = f' ({len(known)} known issue)' if known else ''
        summary.write(
            f"**Run mode:** lean — {len(included)} module(s) tested, "
            f"{len(skipped)} skipped{known_note}. {manifest.get('run_all_reason', '')}\n\n"
        )
    if skipped:
        summary.write('<details><summary>')
        summary.write(f'Skipped {len(skipped)} module(s) — no changes detected or known issue')
        summary.write('</summary>\n\n')
        summary.write('| Module | Reason skipped |\n')
        summary.write('|---|---|\n')
        for row in sorted(skipped, key=lambda item: item['id']):
            summary.write(f"| {row['id']} | {row.get('reason', '')} |\n")
        summary.write('\n</details>\n\n')


def write_noop_summary(summary_path: str, manifest) -> None:
    with open(summary_path, 'a', encoding='utf-8') as summary:
        summary.write('# Compatibility Run Summary\n\n')
        summary.write('## Result: NO-OP — nothing required testing\n\n')
        summary.write(
            'Every module in `config/modules.json` is either green in the ledger, recently '
            'tested, and without an upstream commit in the change window, or carries a '
            'known-issue label for this Puppet major; the harness itself did not change '
            'either. No test jobs were dispatched.\n\n'
        )
        write_run_mode(summary, manifest)


def load_known_ids():
    """Module ids from modules.json, used only to disambiguate artifact names."""
    try:
        from ledger_lib import load_modules_config
        return set(load_modules_config(os.environ.get('MODULES_FILE', 'config/modules.json')))
    except Exception:  # noqa: BLE001 - optional hint; never block the summary
        return None


def main() -> int:
    root = os.environ.get('STATUS_ROOT', 'all-artifacts')
    summary_path = os.environ['GITHUB_STEP_SUMMARY']
    manifest = load_skip_manifest()

    unit_counts = {'clean': 0, 'warning': 0, 'failure': 0}
    acceptance_counts = {'clean': 0, 'warning': 0, 'failure': 0}

    # module-status.json is untrusted (written in jobs that run module code):
    # only top-level files of matrix-named artifacts are read, identity comes from
    # the artifact name, and every field is validated. See ledger_lib.
    rows = collect_status_rows(root, known_ids=load_known_ids(), valid_majors=load_known_majors())

    # A lean run that selected no modules is a legitimate no-op, not a failure and
    # not a green "all modules pass" claim. Say so and stop before the results
    # tables, which would otherwise render as empty and read as zero coverage.
    if not rows and manifest is not None and not manifest.get('included'):
        write_noop_summary(summary_path, manifest)
        print('Run result: NO-OP - no module required testing this run.')
        print(f"  {len(manifest.get('skipped', []))} module(s) skipped; harness unchanged.")
        emit('notice', 'Run result', 'no-op: no module required testing this run')
        return 0

    if not rows and manifest is not None and manifest.get('included'):
        emit(
            'warning',
            'Missing results',
            f"{len(manifest['included'])} module(s) were selected for testing but no "
            'status artifacts were found; test jobs may have failed to start.',
        )

    rows.sort(key=lambda item: (item['lane'], item['id'], item['acceptance_target']))

    unit_rows = [row for row in rows if row.get('lane', 'unit') == 'unit']
    acceptance_rows = [row for row in rows if row.get('lane', 'unit') == 'acceptance']

    for row in unit_rows:
        unit_counts[row['class']] = unit_counts.get(row['class'], 0) + 1
    for row in acceptance_rows:
        acceptance_counts[row['class']] = acceptance_counts.get(row['class'], 0) + 1

    unit_warning_rows = [row for row in unit_rows if row['class'] == 'warning']
    unit_failure_rows = [row for row in unit_rows if row['class'] == 'failure']
    acceptance_warning_rows = [row for row in acceptance_rows if row['class'] == 'warning']
    acceptance_failure_rows = [row for row in acceptance_rows if row['class'] == 'failure']
    metadata_mismatch_rows = [row for row in unit_rows if row.get('metadata_status') != 'supported']

    with open(summary_path, 'a', encoding='utf-8') as summary:
        summary.write('# Compatibility Run Summary\n\n')

        if manifest is not None:
            write_run_mode(summary, manifest)

        summary.write('## Unit Compatibility (gating)\n\n')
        summary.write('| Module | Class | State | Metadata | Dependency | Documentation |\n')
        summary.write('|---|---|---|---|---|---|\n')
        for row in unit_rows:
            summary.write(
                f"| {row['id']} | {row['class']} | {row['compatibility_state']} | {row['metadata_status']} | {row['dependency_status']} | {row.get('documentation_status', 'unknown')} |\n"
            )

        summary.write('\n')
        summary.write(
            f"**Unit totals:** clean={unit_counts.get('clean', 0)}, warning={unit_counts.get('warning', 0)}, failure={unit_counts.get('failure', 0)}\n"
        )

        if acceptance_rows:
            summary.write('\n## Acceptance Coverage\n\n')
            summary.write('| Module | Target | Class | State | Metadata | Dependency | Documentation |\n')
            summary.write('|---|---|---|---|---|---|---|\n')
            for row in acceptance_rows:
                summary.write(
                    f"| {row['id']} | {row.get('acceptance_target') or 'n/a'} | {row['class']} | {row['compatibility_state']} | {row['metadata_status']} | {row['dependency_status']} | {row.get('documentation_status', 'unknown')} |\n"
                )

            summary.write('\n')
            summary.write(
                f"**Acceptance totals:** clean={acceptance_counts.get('clean', 0)}, warning={acceptance_counts.get('warning', 0)}, failure={acceptance_counts.get('failure', 0)}\n"
            )

        if metadata_mismatch_rows:
            summary.write(f'\n**Metadata Notices:** {len(metadata_mismatch_rows)} module(s) have metadata mismatches (see notices for details)\n')

        if unit_warning_rows:
            summary.write('\n## Unit Warnings\n\n')
            for row in unit_warning_rows:
                summary.write(f"- {row['id']}: {md_escape(row['message'])}\n")

        if unit_failure_rows:
            summary.write('\n## Unit Failures\n\n')
            for row in unit_failure_rows:
                summary.write(f"- {row['id']}: {md_escape(row['message'])}\n")

        if acceptance_warning_rows:
            summary.write('\n## Acceptance Warnings\n\n')
            for row in acceptance_warning_rows:
                summary.write(f"- {row['id']} ({row.get('acceptance_target') or 'n/a'}): {md_escape(row['message'])}\n")

        if acceptance_failure_rows:
            summary.write('\n## Acceptance Failures\n\n')
            for row in acceptance_failure_rows:
                summary.write(f"- {row['id']} ({row.get('acceptance_target') or 'n/a'}): {md_escape(row['message'])}\n")

    if manifest is not None:
        included = manifest.get('included', [])
        skipped = manifest.get('skipped', [])
        if manifest.get('run_all'):
            print(f"Run mode: FULL - {manifest.get('run_all_reason', 'run_all')}")
        else:
            print(f"Run mode: LEAN - tested {len(included)}, skipped {len(skipped)} (no changes or known issue)")
            for row in sorted(skipped, key=lambda item: item['id']):
                print(f"  skipped {row['id']}: {row.get('reason', '')}")
        emit(
            'notice',
            'Run mode',
            f"{'full' if manifest.get('run_all') else 'lean'}: "
            f"tested={len(included)} skipped={len(skipped)}",
        )

    if unit_warning_rows:
        print('Unit warnings detected:')
        for row in unit_warning_rows:
            print(f"- {row['id']}: {row['message']}")
            emit('warning', row['id'], row['message'])

    if unit_failure_rows:
        print('Unit failures detected:')
        for row in unit_failure_rows:
            print(f"- {row['id']}: {row['message']}")
            emit('error', row['id'], row['message'])

    if acceptance_warning_rows or acceptance_failure_rows:
        print('Acceptance issues detected:')
        for row in acceptance_warning_rows:
            print(f"- {row['id']} ({row.get('acceptance_target') or 'n/a'}): {row['message']}")
            emit('warning', f"{row['id']} acceptance {row.get('acceptance_target') or 'n/a'}", row['message'])
        for row in acceptance_failure_rows:
            print(f"- {row['id']} ({row.get('acceptance_target') or 'n/a'}): {row['message']}")
            emit('error', f"{row['id']} acceptance {row.get('acceptance_target') or 'n/a'}", row['message'])

    if unit_counts.get('warning', 0) > 0:
        emit(
            'warning',
            'Unit compatibility summary',
            f"{unit_counts['warning']} module(s) with warnings; {unit_counts.get('clean', 0)} clean; {unit_counts.get('failure', 0)} failed.",
        )

    if acceptance_rows:
        acceptance_level = 'error' if acceptance_counts.get('failure', 0) > 0 else 'warning' if acceptance_counts.get('warning', 0) > 0 else 'notice'
        emit(
            acceptance_level,
            'Acceptance coverage summary',
            f"acceptance clean={acceptance_counts.get('clean', 0)} warning={acceptance_counts.get('warning', 0)} failure={acceptance_counts.get('failure', 0)}",
        )

    if unit_counts.get('failure', 0) > 0:
        emit(
            'error',
            'Unit compatibility summary',
            f"{unit_counts['failure']} module(s) failed; {unit_counts.get('warning', 0)} warning; {unit_counts.get('clean', 0)} clean.",
        )
        return 1

    if acceptance_counts.get('failure', 0) > 0:
        return 1

    emit(
        'notice',
        'Unit compatibility summary',
        f"All failing modules cleared. clean={unit_counts.get('clean', 0)} warning={unit_counts.get('warning', 0)}",
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())