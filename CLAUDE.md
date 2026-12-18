# Claude Code Guide

This project is a proof-of-concept external harness for testing community Puppet modules (primarily Vox Pupuli) against specific Puppet Core releases, via GitHub Actions — without modifying the source of any tested module.

## Key commands

```bash
# Install Ruby dependencies
bundle install

# Validate modules config
python scripts/validate_modules_config.py --config config/modules.json --schema config/modules.schema.json

# Validate known-issue labels (config/known-issues.json; absent or {} is valid)
python scripts/validate_known_issues.py

# Run locally (replace values as needed)
ruby bin/puppet-module-tester \
  --modules-file config/modules.json \
  --profiles-file profiles/puppet_profiles.json \
  --profile 8-latest-maintained \
  --metadata-mode warn \
  --workspace-dir workspace \
  --output-dir results/local
```

## Tech stack

- **Ruby, profile-driven** — core runner (`lib/`, `bin/`, `scripts/*.rb`) runs under whichever Ruby the active profile's `ruby_version` specifies (`.github/actions/run-module-test/action.yml` resolves it before `ruby/setup-ruby`). Puppet 8 profiles use 3.2.x; Puppet 9 profiles use Ruby 4.0 (see `profiles/puppet_profiles.json` and `docs/puppet-core-9-dual-major-support.md` §8 and its 2026-12-18 update). A module may override that per profile with an optional `ruby_version` map in `modules.json` (e.g. `{"8-latest-maintained": "3.4"}`; keys must be profile names); the actual Ruby and its source are recorded in `compatibility-report.json` (see `docs/module-ruby-version-override.md`).
- **Python 3.11+** — validation and reporting scripts (`scripts/*.py`)
- **PDK** (Puppet Development Kit) — primary test execution path; Rake is the fallback
- **Beaker** — acceptance testing framework (Docker-based SUT)
- **GitHub Actions** — CI/CD platform

## Project layout

```
bin/puppet-module-tester          # CLI entry point
lib/module_tester/
  runner.rb                       # Per-module pipeline (clone → discover → bootstrap → test → classify → report)
  bootstrap.rb                    # Gemfile normalization and patching
  adapters.rb                     # PDK/Rake/Beaker execution
  docker.rb                       # Docker image build for acceptance SUT
  guardrails.rb                   # Safety assertions (puppet gem version, OpenVox check)
  classifier.rb                   # Maps outcome to: pass, warning, fail, harness_error, not_compatible, inconclusive
  metadata.rb                     # metadata.json Puppet version validation
  reporting.rb                    # JSON + Markdown output
config/
  modules.json                    # Module definitions (primary intake file)
  modules.schema.json             # JSON Schema for modules.json
  known-issues.json               # Known-red labels: module id -> Puppet major -> {reason, since} (human-added; bot only clears on green)
  known-issues.schema.json        # JSON Schema for known-issues.json
  beaker/setfiles/                # One YAML per acceptance target OS (el9, ubuntu24, debian13, …)
profiles/puppet_profiles.json     # Puppet Core version pins per profile
scripts/
  build_matrix.rb                 # Generates CI fan-out matrix (filtered by RUN_ALL/INCLUDE_IDS)
  detect_changes.py               # Lean matrix: decides run_all + include/skip per module (a known-issue label waives only the "not green" rule)
  validate_modules_config.py      # Schema validation
  validate_known_issues.py        # Validates known-issues.json (schema + module ids + majors)
  clear_known_issues.py           # Publish step: removes a known-issue label when the module went green
  classify_module_result.py       # Per-job status recording
  summarize_module_statuses.py    # Final aggregated report
  update_ledger.py                # Merge run results into status/ledger.json (upsert + reconcile)
  render_status_dashboard.py      # Render STATUS.md + KNOWN_COMPATIBLE.md from the ledger
  render_acceptance_audit.py      # Render docs/available-acceptance-tests.md from modules.json
  ledger_lib.py                   # Shared id-derivation + config/KNOWN_* parsing
status/ledger.json                # Persistent per-module status ledger (committed by CI)
STATUS.md                         # Generated fleet dashboard (do not hand-edit)
KNOWN_COMPATIBLE.md               # Generated list of fully-validated modules (do not hand-edit)
.github/
  workflows/compatibility-runner-puppet8.yml    # Puppet 8 CI trigger + full pipeline
  workflows/compatibility-runner-puppet9.yml    # Puppet 9 CI trigger + full pipeline (same shape)
  actions/run-module-test/action.yml            # Composite action: run one module's test
  actions/prepare-test-matrix/action.yml        # Composite action: change detection + matrix build
  actions/publish-compatibility-results/action.yml  # Composite action: ledger update + dashboard render
docs/
  architecture-flow.md            # Mermaid diagram + stage reference (keep in sync with code)
  available-acceptance-tests.md   # Generated acceptance-test audit (from modules.json; do not hand-edit)
AGENTS.md                         # Operational rules for coding agents (module intake, CI rules, architecture maintenance)
CONTRIBUTING.md                   # Contributor process and schema rules
KNOWN_INCOMPATIBLE.md             # Modules tested and found incompatible with Puppet Core 8
KNOWN_DEPRECATED.md               # Archived/deprecated modules
```

## Architecture overview

The runner executes a sequential per-module pipeline:

1. **Clone** — git clone at pinned ref
2. **Discover** — detect PDK/Rake, find acceptance tests, read `metadata.json`
3. **Verify Auth** — confirm gem source is reachable
4. **Bootstrap** — normalize Gemfile puppet/facter pins, run `bundle install`; auto-patch and retry once on conflict
5. **Guardrails** — assert puppet gem version matches target, check for OpenVox
6. **Test** — PDK first, Rake fallback; acceptance tests run in Docker (two-stage isolation)
7. **Classify** — map stdout/exit code to a result state
8. **Report** — write `compatibility-report.json`, `compatibility-summary.md`, per-stage logs

### Two-stage Docker isolation (acceptance tests)

When `PUPPET_CORE_API_KEY` is set:
- **Stage 1 (build)**: Docker build with API key as a build arg; key is scrubbed from the image in the same layer.
- **Stage 2 (test)**: Beaker runs with API key and other secrets stripped from the environment. Untrusted module test code cannot exfiltrate the key.

Without an API key, acceptance falls back to FOSS puppet-agent (capped at 8.10.0).

## Configuration

**Local credentials** (never commit): `.puppet-module-tester.local.yml`
```yaml
puppet_core_api_key: "your-key"
puppet_core_source_url: "https://rubygems-puppetcore.puppet.com"
puppet_compat_metadata_mode: "warn"
puppet_compat_target: "8-latest-maintained"
```

**Key environment variables:**
- `PUPPET_CORE_API_KEY` — required for private Puppet Core artifacts
- `PUPPET_COMPAT_METADATA_MODE` — `warn` (default) or `fail`
- `PUPPET_SPLIT_SOURCES=true` — Puppet/Facter from private source; community gems from rubygems.org
- `PUPPET_ENFORCE_EXACT_PUPPET_VERSION=true`
- `--isolated-bootstrap` (runner flag; the runner's own default is off, but CI turns it **on by default**) — run the module's `bundle install` with no Puppet Core credential in its environment, against a locally served copy of the `puppet`/`facter` gems (private-source profiles only; requires `PUPPET_SPLIT_SOURCES=true`). In CI it is set from the `isolated_bootstrap` `workflow_dispatch` input (default `true`); scheduled runs use the repository variable `PUPPET_ISOLATED_BOOTSTRAP` when set (set it to `false` to opt out), else `true`. To switch it off globally, change the `'true'` defaults back to `'false'`: the `isolated_bootstrap` dispatch default and the six `|| 'true'` fallbacks in each runner workflow, and the `isolated-bootstrap` input default in `.github/actions/run-module-test/action.yml`. See `docs/isolated-bootstrap-design.md`.

## Agent operational rules

See **AGENTS.md** for the full set of rules governing module intake, ordering, prereq discovery, beaker setfile management, and architecture diagram maintenance. Key points:

- Vox Pupuli entries go first in `modules.json`, sorted alphabetically by repo name segment. Non-voxpupuli entries go second, sorted by explicit `id`.
- Every non-`voxpupuli` entry must have an explicit `id`.
- Before adding a module, fetch and analyze the remote repository to discover acceptance tests — do not assume absence from local workspace.
- Run schema validation after any `modules.json` edit.
- Known-issue labels (`config/known-issues.json`) are added by humans via PR with a reason, never auto-added; the publish step only clears them when a module goes green. Never use a `ruby_version` override to work around a Ruby 4 failure.
- Update `docs/architecture-flow.md` when changing runner stages, classifier logic, Docker isolation model, or CI workflow.
- When a module is found incompatible: add to `KNOWN_INCOMPATIBLE.md`, remove from `modules.json`.

## Output locations

- Local runs: `results/local/`
- CI artifacts: downloaded to `results/github/` per module matrix entry
- Per-module: `compatibility-report.json`, `compatibility-summary.md`, `.stage-*.log`

## Known constraints

- Acceptance tests require Docker (Linux containers); acceptance always runs on `ubuntu-latest` in CI.
- Ruby version is profile-driven (overridable per module and profile via `ruby_version`), not a single harness-wide pin: 3.2.x for Puppet 8 profiles, 4.0 for Puppet 9 profiles (Puppet 8.21.0's own code was found to crash under Ruby 3.4 — see `docs/puppet-core-9-dual-major-support.md` §8 — so the two majors intentionally run under different Rubies).
- **Ruby 4 policy (Puppet 9):** Puppet Core 9 ships with Ruby 4.0, so Puppet 9 profiles run on Ruby 4.0. A module that cannot run because of Ruby 4 is treated as incompatible / needing an upstream fix. Do **not** work around it with a Puppet 9 `ruby_version` override (e.g. `{"9-latest-maintained": "3.4"}`) in `modules.json`. The override exists only for toolchain needs on Puppet 8 profiles.
- Acceptance targets in `modules.json` are **not per-profile**: a target (setfile or GCP image) applies to both Puppet 8 and Puppet 9 runs, so it must be an OS that Puppet Core 9 packages. Puppet Core 9 has no Debian 12 (bookworm) release package, so Debian 12 is not a supported acceptance target; use an OS the module's own metadata and upstream CI support (Debian 13/trixie, Ubuntu 24.04, ...).
- Windows local development requires long-path support and MSYS2/UCRT build tools (see `README_Windows.md`).
- Modules in `KNOWN_INCOMPATIBLE.md` are excluded from `modules.json` — do not re-add them without new evidence.
