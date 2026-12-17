# Per-module Ruby version override — plan

Status: **draft plan**, not implemented. Test subject: `overlookinfra-file_transfer-agent` (PR #44).

## Problem

Ruby is chosen per **profile** (`profiles/puppet_profiles.json` `ruby_version`: 3.2 for `8-*`, 4.0 for `9-*`).
`file_transfer-agent` pins `choria-mcorpc-support >= 2.28.0` (needs Ruby >= 3.4), so on Puppet 8 / Ruby 3.2 it
dies in `bundle install` with `harness_error` before any test runs. A module's own toolchain can require a
Ruby the profile doesn't provide, and today there is no way to say so.

## Proposal

An optional module-level `ruby_version` in `config/modules.json`. **When present it replaces the profile's
`ruby_version` for that module's jobs; when absent, behaviour is unchanged.**

```json
{ "repo": "...", "id": "...", "ruby_version": "3.4", "acceptance": { ... } }
```

Precedence: module `ruby_version` > profile `ruby_version`. Same field name as the profile so the concept is
one thing.

## Changes

1. **`config/modules.schema.json`** — add `ruby_version`: string, pattern `^\d+\.\d+$` (the `X.Y` form
   `ruby/setup-ruby` and the profiles already use). Update the schema description.
2. **`scripts/build_matrix.rb`** — copy `m['ruby_version']` (default `''`) into the unit, docker-acceptance and
   VM-acceptance rows. Matrix stays major-agnostic.
3. **Both caller workflows** (`compatibility-runner-puppet8.yml`, `-puppet9.yml`) — pass
   `ruby-version: ${{ matrix.module.ruby_version }}` to `run-module-test` in all three test jobs.
4. **`.github/actions/run-module-test/action.yml`** — new input `ruby-version` (default `''`). In the
   "Resolve Ruby version" step, use it when non-empty, else the profile value; read via env var (not
   interpolated, same hardening as `PROFILE_NAME`). Log which source won. This is the only
   `ruby/setup-ruby` call site, so no other workflow needs to change.
5. **Runner reporting (small)** — record the actual `RUBY_VERSION` and `ruby_version_source`
   (`profile` | `module`) in `compatibility-report.json` so a result is never ambiguous about which Ruby
   produced it.
6. **Docs** — `AGENTS.md` / `CONTRIBUTING.md` field list, `CLAUDE.md` "Ruby, profile-driven" line,
   `docs/puppet-core-9-dual-major-support.md` §8 (note the override), `docs/architecture-flow.md` if the CI
   stage description changes.

No change needed: ledger and change detection already key on the module's config and per-major slice; the
single-module config step only forwards `repo`/`ref`, and Ruby is resolved before it runs.

## Open risks

- **Puppet 8 on Ruby 3.4 may hit the known `openssl` crash** (§8: Puppet 8.21 `monkey_patches.rb` vs frozen
  `OpenSSL::SSL::SSLContext::DEFAULT_PARAMS` with `openssl` gem 4.0.2). It depended on a transitive
  resolution; this module's Gemfile is small, so it may not trigger. **This is the thing the test answers.**
  If it does crash, the override mechanism still stands, but Puppet 8 for this module stays blocked and we
  decide separately (e.g. an `openssl < 4.0` pin) — not built speculatively.
- Harness `Gemfile` allows Ruby `>= 3.2, < 4.1`, so 3.4 passes the runner's own bootstrap and floor guard.
- Override can't tell "needs newer Ruby" from "wrong Ruby"; it is a blunt per-module setting, so require a
  comment/reason convention in the PR that adds it.
- Ruby 3.4 also affects acceptance (Beaker runs on the host Ruby); no acceptance module uses the override yet.

## Validation

1. Schema + unit checks: `validate_modules_config.py` accepts a valid `ruby_version`, rejects `"3"`, `"3.4.1"`, `3.4` (number).
2. `build_matrix.rb` emits the field; absent field yields `''`.
3. Live: add `"ruby_version": "3.4"` to `file_transfer-agent`, dispatch the **Puppet 8** workflow with
   `modules_json` for that module only. Success = job log shows Ruby 3.4 from `module` source and the result
   is either `compatible` or a *new* failure (e.g. `openssl`), not the Ruby-resolution `harness_error`.
4. Re-run Puppet 9 to confirm the override is harmless there.
5. Confirm a module with no override still resolves from the profile (e.g. any existing quick-test entry).
