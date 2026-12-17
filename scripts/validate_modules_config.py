#!/usr/bin/env python3
"""Validate config/modules.json against config/modules.schema.json."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator

DEFAULT_PROFILES_PATH = Path(__file__).resolve().parent.parent / "profiles" / "puppet_profiles.json"


def load_json(path: Path) -> object:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        print(f"ERROR: File not found: {path}")
        sys.exit(1)
    except json.JSONDecodeError as exc:
        print(f"ERROR: Invalid JSON in {path}: line {exc.lineno}, column {exc.colno}: {exc.msg}")
        sys.exit(1)


def format_path(parts: list[object]) -> str:
    if not parts:
        return "$"

    out = "$"
    for part in parts:
        if isinstance(part, int):
            out += f"[{part}]"
        else:
            out += f".{part}"
    return out


def load_profile_names(path: Path) -> set[str]:
    data = load_json(path)
    return {p["name"] for p in data.get("profiles", []) if isinstance(p, dict) and "name" in p}


def check_ruby_version_profiles(config: object, profile_names: set[str]) -> list[str]:
    """Return an error per module ruby_version key that is not a known profile name.

    The schema already guarantees ruby_version is an object of X.Y strings; this
    cross-file check stops a typo'd key from silently overriding nothing.
    """
    errors: list[str] = []
    modules = config.get("modules", []) if isinstance(config, dict) else []
    for index, module in enumerate(modules):
        overrides = module.get("ruby_version") if isinstance(module, dict) else None
        if not isinstance(overrides, dict):
            continue
        for key in overrides:
            if key not in profile_names:
                errors.append(
                    f"$.modules[{index}].ruby_version: '{key}' is not a profile name "
                    f"(known: {', '.join(sorted(profile_names))})"
                )
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate modules.json against JSON Schema")
    parser.add_argument("--config", required=True, help="Path to modules.json")
    parser.add_argument("--schema", required=True, help="Path to modules.schema.json")
    parser.add_argument(
        "--profiles",
        default=str(DEFAULT_PROFILES_PATH),
        help="Path to puppet_profiles.json (ruby_version keys must be profile names in it)",
    )
    args = parser.parse_args()

    config_path = Path(args.config)
    schema_path = Path(args.schema)

    config = load_json(config_path)
    schema = load_json(schema_path)

    validator = Draft202012Validator(schema)
    errors = sorted(validator.iter_errors(config), key=lambda err: list(err.path))

    if errors:
        print(f"ERROR: {config_path} failed schema validation against {schema_path}.")
        for err in errors:
            path = format_path(list(err.path))
            print(f"  - {path}: {err.message}")
        return 1

    profile_errors = check_ruby_version_profiles(config, load_profile_names(Path(args.profiles)))
    if profile_errors:
        print(f"ERROR: {config_path} has invalid ruby_version profile keys (checked against {args.profiles}).")
        for message in profile_errors:
            print(f"  - {message}")
        return 1

    print(f"OK: {config_path} is valid against {schema_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
