"""Merge this run's module-status.json results into the persistent status ledger.

Semantics (see docs/lean-testing-and-status-ledger-design.md and
docs/puppet-core-9-dual-major-support.md §3):
- Upsert ONLY the modules present in this run's artifacts. A module absent from
  the run is left untouched — absence never downgrades or deletes an entry.
- Seed a `never-tested` entry for any modules.json module not yet in the ledger.
- Reconcile every entry against modules.json + KNOWN_* files to set disposition.
- Test outcomes (`unit`, `acceptance`, `puppet_core_version`, `metadata_status`,
  `dependency_status`, `documentation_status`, `coverage_state`) are nested per
  Puppet major under `puppet_majors[major]`. The major comes from each row's
  `puppet_major`, stamped by classify_module_result.py from the run's profile.
  A row without one (written before that field existed) defaults to major 8.
- module-status.json files are UNTRUSTED (they come out of jobs running module
  code). Only `<STATUS_ROOT>/<artifact>/module-status.json` is read; the id, lane
  and acceptance target come from the matrix-assigned artifact name, and every
  field is validated (see ledger_lib.collect_status_rows). Rejected rows are
  skipped with a warning annotation. The existing ledger is also sanitized on
  load so a previously poisoned entry is dropped rather than carried forward.
- `validated_versions[version]` records the last time that major's currently
  pinned version was confirmed fully compatible; a failure on the current pin
  retracts its entry. See ledger_lib.record_validated_version and
  docs/lean-testing-and-status-ledger-design.md.

Environment:
  STATUS_ROOT              artifact root to walk (default: all-artifacts)
  LEDGER_FILE              ledger path (default: status/ledger.json)
  MODULES_FILE             modules config (default: config/modules.json)
  KNOWN_INCOMPATIBLE_FILE  default: KNOWN_INCOMPATIBLE.md
  KNOWN_DEPRECATED_FILE    default: KNOWN_DEPRECATED.md
  GITHUB_RUN_ID, GITHUB_SHA  optional provenance stamped onto updated entries
"""

import datetime
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ledger_lib import (  # noqa: E402
    DEFAULT_MAJOR,
    collect_status_rows,
    is_fully_compatible,
    is_pass,
    load_known_majors,
    load_modules_config,
    parse_known_ids,
    record_validated_version,
    sanitize_ledger_modules,
)

SCHEMA_VERSION = 3
_CLASS_RANK = {'clean': 0, 'warning': 1, 'failure': 2}


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def worst_class(classes):
    ranked = [c for c in classes if c in _CLASS_RANK]
    if not ranked:
        return 'none'
    return max(ranked, key=lambda c: _CLASS_RANK[c])


def load_ledger(path):
    if os.path.exists(path):
        with open(path, 'r', encoding='utf-8') as handle:
            data = json.load(handle)
        if not isinstance(data, dict):
            data = {}
        data['modules'] = sanitize_ledger_modules(data.get('modules'))
        return data
    return {'schema_version': SCHEMA_VERSION, 'modules': {}}


def coverage_state(major_entry, cfg):
    unit = major_entry.get('unit')
    if not unit:
        return 'never-tested'
    if not is_pass(unit.get('class')):
        return 'unit-failing'
    # Acceptance disposition comes from config (not from whether a run happened),
    # so we can distinguish "no tests exist" (N/A) from "tests exist but can't run
    # here" (blocked/pending). See docs/lean-testing-and-status-ledger-design.md §4.2.
    status = (cfg or {}).get('acceptance_status', 'none')
    if status == 'none':
        return 'unit-only'
    if status == 'blocked':
        return 'acceptance-blocked'
    if status == 'pending':
        return 'unit-pass/acceptance-pending'
    # status == 'running': coverage depends on whether acceptance actually ran/passed.
    acceptance = major_entry.get('acceptance')
    if not acceptance or not acceptance.get('targets'):
        return 'unit-pass/acceptance-pending'
    if is_pass(acceptance.get('class')):
        return 'unit+acceptance'
    return 'acceptance-failing'


def upsert_results(modules, config, rows, now):
    run_id = os.environ.get('GITHUB_RUN_ID', '')
    harness_sha = os.environ.get('GITHUB_SHA', '')[:7]

    by_id_major = {}
    for row in rows:
        major = row['puppet_major']
        by_id_major.setdefault((row['id'], major), []).append(row)

    for (module_id, major), group in by_id_major.items():
        entry = modules.setdefault(module_id, {})
        cfg = config.get(module_id, {})
        if cfg.get('repo'):
            entry['repo'] = cfg['repo']
        if cfg.get('ref'):
            entry['ref'] = cfg['ref']

        major_entry = entry.setdefault('puppet_majors', {}).setdefault(major, {})

        for row in group:
            version = row.get('puppet_core_version')
            if version and version != 'unknown':
                major_entry['puppet_core_version'] = version

            if row.get('lane', 'unit') == 'unit':
                major_entry['unit'] = {
                    'class': row.get('class', 'failure'),
                    'compatibility_state': row.get('compatibility_state', 'unknown'),
                    'tested_at': row.get('tested_at', now),
                    'last_run_id': run_id,
                    'last_harness_sha': harness_sha,
                }
                major_entry['metadata_status'] = row.get('metadata_status', 'unknown')
                major_entry['dependency_status'] = row.get('dependency_status', 'unknown')
                major_entry['documentation_status'] = row.get('documentation_status', 'unknown')
            else:
                acceptance = major_entry.setdefault('acceptance', {})
                targets = acceptance.setdefault('targets', {})
                target_name = row.get('acceptance_target') or 'default'
                targets[target_name] = row.get('class', 'failure')
                acceptance['tested_at'] = row.get('tested_at', now)

        if 'acceptance' in major_entry:
            major_entry['acceptance']['class'] = worst_class(major_entry['acceptance'].get('targets', {}).values())


def latest_tested_at(major_entry, default):
    # ISO-8601 'YYYY-MM-DDTHH:MM:SSZ' timestamps sort correctly as strings.
    stamps = [
        major_entry.get('unit', {}).get('tested_at'),
        major_entry.get('acceptance', {}).get('tested_at'),
    ]
    stamps = [s for s in stamps if s]
    return max(stamps) if stamps else default


def prune_stale_acceptance_targets(major_entry, configured_targets):
    """Drop ledger acceptance targets no longer configured in modules.json.

    Without this, a removed or renamed target keeps its last (possibly failing)
    result forever and drags the module's acceptance class down via worst_class.
    No-op when the config names no explicit targets (default setfile path).
    """
    acceptance = major_entry.get('acceptance')
    if not acceptance or not configured_targets:
        return
    targets = acceptance.get('targets') or {}
    kept = {name: cls for name, cls in targets.items() if name in configured_targets}
    if len(kept) == len(targets):
        return
    acceptance['targets'] = kept
    acceptance['class'] = worst_class(kept.values())


def reconcile(modules, config, now):
    incompatible_ids = parse_known_ids(os.environ.get('KNOWN_INCOMPATIBLE_FILE', 'KNOWN_INCOMPATIBLE.md'))
    deprecated_ids = parse_known_ids(os.environ.get('KNOWN_DEPRECATED_FILE', 'KNOWN_DEPRECATED.md'))

    # Seed never-tested entries for config modules not yet in the ledger.
    for module_id, cfg in config.items():
        if module_id not in modules:
            modules[module_id] = {'repo': cfg['repo'], 'ref': cfg['ref']}

    for module_id, entry in modules.items():
        cfg = config.get(module_id)
        if cfg is not None:
            entry['disposition'] = 'active'
            entry['deprecated'] = cfg.get('deprecated', False)
            entry['acceptance_configured'] = cfg.get('acceptance_enabled', False)
            entry['acceptance_status'] = cfg.get('acceptance_status', 'none')
            reason = cfg.get('acceptance_reason', '')
            if reason:
                entry['acceptance_reason'] = reason
            else:
                entry.pop('acceptance_reason', None)
        elif module_id in incompatible_ids:
            entry['disposition'] = 'incompatible'
        elif module_id in deprecated_ids:
            entry['disposition'] = 'deprecated'
        else:
            entry['disposition'] = 'removed-without-disposition'

        for major_entry in entry.get('puppet_majors', {}).values():
            if cfg is not None:
                prune_stale_acceptance_targets(major_entry, cfg.get('acceptance_targets') or [])
            major_entry['coverage_state'] = coverage_state(major_entry, cfg)
            version = major_entry.get('puppet_core_version')
            if version:
                compatible = is_fully_compatible(major_entry, entry)
                record_validated_version(major_entry, version, compatible, latest_tested_at(major_entry, now))


def main():
    ledger_file = os.environ.get('LEDGER_FILE', 'status/ledger.json')
    modules_file = os.environ.get('MODULES_FILE', 'config/modules.json')
    status_root = os.environ.get('STATUS_ROOT', 'all-artifacts')

    now = utc_now()
    ledger = load_ledger(ledger_file)
    if ledger['modules'] and ledger.get('schema_version') != SCHEMA_VERSION:
        sys.exit(
            f"{ledger_file} is schema_version {ledger.get('schema_version')!r}, expected {SCHEMA_VERSION}. "
            'Run scripts/backfill_validated_versions.py against it first.'
        )
    config = load_modules_config(modules_file)
    rows = collect_status_rows(status_root, known_ids=set(config), valid_majors=load_known_majors())

    upsert_results(ledger['modules'], config, rows, now)
    reconcile(ledger['modules'], config, now)

    ledger['schema_version'] = SCHEMA_VERSION
    ledger['generated_at'] = now

    os.makedirs(os.path.dirname(ledger_file) or '.', exist_ok=True)
    with open(ledger_file, 'w', encoding='utf-8') as handle:
        json.dump(ledger, handle, indent=2, sort_keys=True)
        handle.write('\n')

    updated = len({row['id'] for row in rows})
    print(f"Ledger updated: {updated} module(s) from this run, {len(ledger['modules'])} total tracked.")
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
