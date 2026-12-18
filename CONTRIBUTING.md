# Contributing

This project uses [config/modules.json](config/modules.json) to define which upstream Puppet modules are tested.

## Add a module

1. Open [config/modules.json](config/modules.json).
2. Add a new object under `modules`.
3. At minimum, set `repo`.
4. Optionally set `ref`, `id`, `os`, and `prereqs`.

Minimal example:

```json
{
  "repo": "https://github.com/voxpupuli/puppet-firewalld",
  "ref": "master"
}
```

Example with optional fields:

```json
{
  "id": "puppet-augeasproviders_core",
  "repo": "https://github.com/voxpupuli/puppet-augeasproviders_core",
  "ref": "master",
  "os": "ubuntu-latest",
  "prereqs": {
    "apt": ["libaugeas-dev", "augeas-tools", "pkg-config", "build-essential"]
  }
}
```

Use `os` for modules that require a specific GitHub Actions runner, such as Windows-only modules. If omitted, the workflow defaults to `ubuntu-latest`.

## Validate modules.json against schema

Schema file: [config/modules.schema.json](config/modules.schema.json)

Validation script: [scripts/validate_modules_config.py](scripts/validate_modules_config.py)

Run locally:

```bash
python -m pip install --require-hashes -r requirements.txt
python scripts/validate_modules_config.py --config config/modules.json --schema config/modules.schema.json
```

Expected success output:

```text
OK: config/modules.json is valid against config/modules.schema.json
```

If invalid, the script prints path-based errors and exits non-zero.

## Known issues (known-red labels)

If a module is known to fail on a Puppet major and you want the nightly run to stop re-testing it there, add an entry to [config/known-issues.json](config/known-issues.json) in a PR. Entries are keyed by module `id` then Puppet **major** (`"9"`, not a profile name) and need a `reason` and a `since` date:

```json
{
  "puppet-boolean": {
    "9": { "reason": "Ruby 4: voxpupuli-acceptance ~> 1.0 caps Ruby < 4", "since": "2026-12-18" }
  }
}
```

The module is still retested when the harness changes (including a Puppet version bump), when its upstream gets a commit, and at least every 30 days; it stays red on the dashboard, annotated with the reason. CI removes the entry automatically once the module goes green — it never adds entries. Validate with `python scripts/validate_known_issues.py` (schema: [config/known-issues.schema.json](config/known-issues.schema.json)). An absent file or `{}` means nothing is labeled.

## CI validation gate

The GitHub Actions workflow validates [config/modules.json](config/modules.json) before building the module matrix.

Workflows: [.github/workflows/compatibility-runner-puppet8.yml](.github/workflows/compatibility-runner-puppet8.yml) and [.github/workflows/compatibility-runner-puppet9.yml](.github/workflows/compatibility-runner-puppet9.yml) (one per Puppet major; both validate identically)

If schema validation fails, the `prepare` job fails and module test jobs are blocked.

## Schema reference

Top-level shape:

```json
{
  "modules": [
    {
      "repo": "https://github.com/org/repo",
      "ref": "main"
    }
  ]
}
```

Field definitions for each module item:

- `repo` (required, string): Git repository URL. Must start with `https://` or `git@`.
- `ref` (optional, string): Branch, tag, or commit-ish to clone. Defaults to `main` in runner logic when omitted.
- `id` (optional, string): Stable identifier for reporting/artifacts. Allowed characters: letters, numbers, `_`, `.`, `-`.
- `os` (optional, string): Allowed values are `ubuntu-latest`, `windows-latest`, `macos-latest`. The workflow uses this to choose `runs-on`. Defaults to `ubuntu-latest` when omitted.
- `prereqs` (optional, object): Package-manager specific prerequisites.
- `ruby_version` (optional, object): Per-module Ruby override, keyed by profile name from `profiles/puppet_profiles.json` (e.g. `{"8-latest-maintained": "3.4"}`). Values are `X.Y` strings (`"3.4"`, not `"3"` or `"3.4.1"`). When the active profile has an entry it replaces that profile's `ruby_version` for the module's jobs; other profiles are unchanged. A key that is not a profile name fails validation. Use only when the module's own toolchain needs a Ruby its profile doesn't provide, and state why in the PR. See `docs/module-ruby-version-override.md`.

`prereqs` subfields (each optional):

- `apt`: array of package names
- `dnf`: array of package names
- `yum`: array of package names
- `apk`: array of package names
- `brew`: array of package names
- `choco`: array of package names
- `pacman`: array of package names

Rules for each package list:

- Must be an array of non-empty strings.
- Must not contain duplicates.

## Common mistakes

- Missing required `repo`.
- Extra unexpected keys in module objects.
- Empty package names in `prereqs` lists.
- `ruby_version` keyed by a Puppet major (`"8"`) or a typo instead of an exact profile name, or valued `"3"`/`"3.4.1"`.
- Invalid `id` characters.
- Invalid `repo` format (must start with `https://` or `git@`).

## Recommended PR checklist

- Add/update module entries in [config/modules.json](config/modules.json).
- Run schema validation locally.
- Ensure no duplicate `id` values in the list.
- Include `prereqs` for modules with known native/system package requirements.

## Python dependencies

Python dependencies are declared in `requirements.in` (human-edited, direct deps only) and locked, with
transitive dependencies and hashes, in `requirements.txt`. CI installs with `--require-hashes`. To bump
or add a dependency, edit `requirements.in` and regenerate (use Python 3.11, matching CI):

```bash
python -m pip install pip-tools
pip-compile --generate-hashes --strip-extras -o requirements.txt requirements.in
```

Scan the lock with `pip-audit -r requirements.txt`.
