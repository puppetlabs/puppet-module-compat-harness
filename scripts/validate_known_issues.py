#!/usr/bin/env python3
"""Validate config/known-issues.json (see docs/lean-testing-and-status-ledger-design.md).

Checks, in order:
  1. JSON Schema (config/known-issues.schema.json): shape, non-empty reason,
     YYYY-MM-DD `since`.
  2. `since` is a real calendar date.
  3. Every module id exists in modules.json (ids derived exactly as the ledger does).
  4. Every major key is a puppet_major present in profiles/puppet_profiles.json.

An absent file, or a file containing only `{}`, is valid (nothing labeled).
"""

from __future__ import annotations

import argparse
import datetime
import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ledger_lib import load_modules_config  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent


def format_path(parts) -> str:
    out = "$"
    for part in parts:
        out += f"[{part}]" if isinstance(part, int) else f".{part}"
    return out


def profile_majors(profiles_path: Path) -> set[str]:
    data = json.loads(profiles_path.read_text(encoding="utf-8"))
    return {str(p["puppet_major"]) for p in data.get("profiles", []) if isinstance(p, dict) and "puppet_major" in p}


def collect_errors(data, schema, module_ids: set[str], majors: set[str]) -> list[str]:
    errors = [
        f"{format_path(list(err.path))}: {err.message}"
        for err in sorted(Draft202012Validator(schema).iter_errors(data), key=lambda e: list(e.path))
    ]
    if errors or not isinstance(data, dict):
        return errors  # cross-file checks assume a schema-valid shape

    for module_id, by_major in data.items():
        if module_id not in module_ids:
            errors.append(f"$.{module_id}: module id is not in modules.json")
        for major, entry in by_major.items():
            if major not in majors:
                errors.append(
                    f"$.{module_id}.{major}: '{major}' is not a puppet_major in profiles "
                    f"(known: {', '.join(sorted(majors, key=int))})"
                )
            try:
                datetime.date.fromisoformat(entry["since"])
            except ValueError:
                errors.append(f"$.{module_id}.{major}.since: '{entry['since']}' is not a valid calendar date")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate known-issues.json")
    parser.add_argument("--config", default=str(ROOT / "config" / "known-issues.json"))
    parser.add_argument("--schema", default=str(ROOT / "config" / "known-issues.schema.json"))
    parser.add_argument("--modules", default=str(ROOT / "config" / "modules.json"))
    parser.add_argument("--profiles", default=str(ROOT / "profiles" / "puppet_profiles.json"))
    args = parser.parse_args()

    config_path = Path(args.config)
    if not config_path.exists():
        print(f"OK: {config_path} is absent (no known-issue labels)")
        return 0
    try:
        data = json.loads(config_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        print(f"ERROR: Invalid JSON in {config_path}: line {exc.lineno}, column {exc.colno}: {exc.msg}")
        return 1

    schema = json.loads(Path(args.schema).read_text(encoding="utf-8"))
    errors = collect_errors(
        data, schema, set(load_modules_config(args.modules)), profile_majors(Path(args.profiles))
    )
    if errors:
        print(f"ERROR: {config_path} is invalid.")
        for message in errors:
            print(f"  - {message}")
        return 1

    print(f"OK: {config_path} is valid against {args.schema}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
