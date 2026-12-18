#!/usr/bin/env python3
"""Validate config/modules.json against config/modules.schema.json."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

from jsonschema import Draft202012Validator

DEFAULT_PROFILES_PATH = Path(__file__).resolve().parent.parent / "profiles" / "puppet_profiles.json"

# Strict twins of the schema's host name / role / rake task patterns. Python's
# `$` also matches before a trailing newline, so the schema's `^...$` accepts
# "name\n"; these are matched with fullmatch (== Ruby's \A...\z) so the same
# strings the runner rejects (Vm::HOST_NAME_PATTERN) are rejected here too.
HOST_NAME_RE = re.compile(r"[a-z][a-z0-9-]{0,62}")
HOST_ROLE_RE = re.compile(r"[A-Za-z0-9_.-]+")
RAKE_TASK_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_:.-]*(\[[A-Za-z0-9_,.-]*\])?")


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


def check_vm_hosts(config: object) -> list[str]:
    """Return an error per multi-host target that breaks a rule the schema can't express.

    The schema guarantees each host has a well-formed name/image/roles and that
    `hosts` has at least two entries. What it cannot say (docs/multi-host-
    acceptance-design.md §5.2): host names are unique within a target, and
    exactly one host carries the `default` role (Beaker needs exactly one
    default host). Image names are not checked here: the image -> platform map
    (Vm::PLATFORM_BY_IMAGE) lives in Ruby, and the runner validates every host's
    image before it provisions anything.
    """
    errors: list[str] = []
    modules = config.get("modules", []) if isinstance(config, dict) else []
    for m_idx, module in enumerate(modules):
        acceptance = module.get("acceptance") if isinstance(module, dict) else None
        targets = acceptance.get("targets") if isinstance(acceptance, dict) else None
        if not isinstance(targets, list):
            continue
        for t_idx, target in enumerate(targets):
            task = target.get("acceptance_rake_task") if isinstance(target, dict) else None
            if isinstance(task, str) and not RAKE_TASK_RE.fullmatch(task):
                errors.append(
                    f"$.modules[{m_idx}].acceptance.targets[{t_idx}].acceptance_rake_task: "
                    f"invalid rake task {task!r} (must not start with '-' or contain whitespace/newlines)"
                )
            hosts = target.get("hosts") if isinstance(target, dict) else None
            if not isinstance(hosts, list):
                continue
            where = f"$.modules[{m_idx}].acceptance.targets[{t_idx}].hosts"
            for host in hosts:
                if not isinstance(host, dict):
                    continue
                name = host.get("name")
                if isinstance(name, str) and not HOST_NAME_RE.fullmatch(name):
                    errors.append(f"{where}: invalid host name {name!r}")
                for role in host.get("roles") or []:
                    if isinstance(role, str) and not HOST_ROLE_RE.fullmatch(role):
                        errors.append(f"{where}: invalid role {role!r} on host {name!r}")
            names = [h.get("name") for h in hosts if isinstance(h, dict)]
            duplicates = sorted({n for n in names if names.count(n) > 1})
            if duplicates:
                errors.append(f"{where}: duplicate host name(s): {', '.join(map(str, duplicates))}")
            default_hosts = [
                h.get("name")
                for h in hosts
                if isinstance(h, dict) and "default" in (h.get("roles") or [])
            ]
            if len(default_hosts) != 1:
                errors.append(
                    f"{where}: exactly one host must have the 'default' role, "
                    f"found {len(default_hosts)}"
                    + (f" ({', '.join(map(str, default_hosts))})" if default_hosts else "")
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

    host_errors = check_vm_hosts(config)
    if host_errors:
        print(f"ERROR: {config_path} has invalid multi-host acceptance targets.")
        for message in host_errors:
            print(f"  - {message}")
        return 1

    print(f"OK: {config_path} is valid against {schema_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
