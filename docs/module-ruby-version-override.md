# Per-module Ruby version override — plan

Policy (2026-12-18): this override is for Puppet 8 profile toolchain needs only. A module that cannot run under Ruby 4 on a Puppet 9 profile is incompatible / needs an upstream fix and must not be given a Puppet 9 override (see `docs/puppet-core-9-dual-major-support.md`, 2026-12-18 update).

Status: **implemented and live-validated** (PR #45). Test subject: `overlookinfra-file_transfer-agent` (PR #44): Puppet 8 on Ruby 3.4 via the override passed (run 50180276087); Puppet 9 stayed on Ruby 4.0 (run 50180281188).

## Problem

Ruby is chosen per **profile** (`profiles/puppet_profiles.json` `ruby_version`: 3.2 for `8-*`, 4.0 for `9-*`).
`file_transfer-agent` pins `choria-mcorpc-support >= 2.28.0` (needs Ruby >= 3.4), so on Puppet 8 / Ruby 3.2 it
dies in `bundle install` with `harness_error` before any test runs. A module's own toolchain can require a
Ruby the profile doesn't provide, and today there is no way to say so.

## Proposal

An optional module-level `ruby_version` map in `config/modules.json`, **keyed by profile name** (the same
names as `profiles/puppet_profiles.json`). When the active profile has an entry, it replaces that profile's
`ruby_version` for the module's jobs. Any profile without an entry, and any module without the field, is
unchanged.

```json
{
  "repo": "...", "id": "overlookinfra-file_transfer-agent",
  "ruby_version": {
    "8-latest-maintained": "3.4",
    "8-previous-maintained": "3.4"
  },
  "acceptance": { ... }
}
```

Precedence: `module.ruby_version[<profile name>]` > profile `ruby_version`. The Puppet 9 profiles are not
listed, so they keep Ruby 4.0. If a Puppet 9 Ruby change is needed later (e.g. 4.2), add
`"9-latest-maintained": "4.2"` to the module that needs it; no code change.

Why profile names rather than majors: profiles are the unit that already owns Ruby, the resolve step already
has the profile name, and it lets one profile (e.g. `8-previous-maintained`) differ from its sibling.
Trade-off: a newly added profile is not covered until a module lists it.

## Changes

1. **`config/modules.schema.json`** — add `ruby_version`: object, `additionalProperties`: string matching
   `^\d+\.\d+$` (the `X.Y` form `ruby/setup-ruby` and the profiles use), non-empty.
2. **`scripts/validate_modules_config.py`** — also check every key is a real profile name in
   `profiles/puppet_profiles.json`, so a typo fails validation instead of silently doing nothing.
3. **`scripts/build_matrix.rb`** — copy `m['ruby_version']` (default `{}`) into the unit, docker-acceptance
   and VM-acceptance rows. Matrix stays major-agnostic.
4. **Both caller workflows** (`compatibility-runner-puppet8.yml`, `-puppet9.yml`) — pass
   `ruby-version-overrides: ${{ toJson(matrix.module.ruby_version) }}` to `run-module-test` in all three
   test jobs.
5. **`.github/actions/run-module-test/action.yml`** — new input `ruby-version-overrides` (JSON, default
   `{}`). In the "Resolve Ruby version" step, look up the active profile name in it; use that value if
   present, else the profile's `ruby_version`. Read via env var (not interpolated), same hardening as
   `PROFILE_NAME`. Log which source won. This is the only `ruby/setup-ruby` call site.
6. **Runner reporting (small)** — record the actual `RUBY_VERSION` and `ruby_version_source`
   (`profile` | `module`) in `compatibility-report.json` so a result is never ambiguous.
7. **Docs** — `AGENTS.md` / `CONTRIBUTING.md` field list, `CLAUDE.md` "Ruby, profile-driven" line,
   `docs/puppet-core-9-dual-major-support.md` §8, `docs/architecture-flow.md` if the CI stage description
   changes.

No change needed: ledger and change detection already key on the module's config and per-major slice; the
single-module config step only forwards `repo`/`ref`, and Ruby is resolved before it runs.

## Open risks

- **Puppet 8 on Ruby 3.4 may hit the known `openssl` crash** (§8: Puppet 8.21 `monkey_patches.rb` vs frozen
  `OpenSSL::SSL::SSLContext::DEFAULT_PARAMS` with `openssl` gem 4.0.2). It depended on a transitive
  resolution; this module's Gemfile is small, so it may not trigger. **This is the thing the test answers.**
  If it does crash, the override mechanism still stands, but Puppet 8 for this module stays blocked and we
  decide separately (e.g. an `openssl < 4.0` pin) — not built speculatively.
- Harness `Gemfile` allows Ruby `>= 3.2, < 4.1`, so 3.4 passes the runner's own bootstrap and floor guard.
- The override is a blunt per-module, per-profile setting; require the PR that adds one to state why.
- Ruby 3.4 also affects acceptance (Beaker runs on the host Ruby); no acceptance module uses the override yet.

## Validation

1. Schema + validator: accepts a valid map; rejects `"3"`, `"3.4.1"`, a bare string/number instead of a map,
   and a key that is not a profile name.
2. `build_matrix.rb` emits the map; absent field yields `{}`.
3. Live, Puppet 8: set the map for `8-latest-maintained` and `8-previous-maintained` to `"3.4"` on
   `file_transfer-agent`, dispatch the **Puppet 8** workflow with `modules_json` for that module only.
   Success = log shows Ruby 3.4 resolved from the module override and the result is `compatible` or a *new*
   failure (e.g. `openssl`), not the Ruby-resolution `harness_error`.
4. Live, Puppet 9: re-run the same module; log must still show Ruby 4.0 from the profile (override not applied).
5. A module with no override still resolves from the profile.
