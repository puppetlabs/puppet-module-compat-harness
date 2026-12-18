# Design: Isolated Bootstrap (Credential-Free Module `bundle install`)

**Status:** Implemented. Canary passed (2026-12-18, both majors). **On by default in CI** since 2026-12-18; the runner's own default is still off. Opt out with repo variable `PUPPET_ISOLATED_BOOTSTRAP=false` (scheduled runs) or the dispatch input.
**Date:** 2026-12-18
**Branch:** `spike/isolated-bootstrap` (draft PR #49)

**Builds on:** [`architecture-flow.md`](architecture-flow.md) (the per-module
pipeline) and the earlier change that makes `Docker.strip_secrets_from_env!`
actually unset variables in child processes (PR #48).

---

## 1. Problem

The runner's bootstrap stage runs `bundle install` inside the cloned module,
with the Puppet Core credential in the child environment. The credential is
needed to reach the private source (`rubygems-puppetcore.puppet.com`), which
hosts only two gems the harness needs: `puppet` and `facter`.

`Runner#build_environment` sets, for private-source profiles:

| Variable | Value |
|---|---|
| `USERNAME` | `forge-key` |
| `PASSWORD` | the API key |
| `BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM` | `forge-key:<API key>` |

Bundler evaluates the module's own `Gemfile` as Ruby, plus the harness-written
`Gemfile.puppetcore` overlay that `eval_gemfile`s it. A community module's
Gemfile can therefore read those variables. After #48, every stage *after*
bootstrap runs without them; bootstrap itself still has them.

The harness's own steps that need the key (the Docker image build, the VM agent
install) run harness-written scripts only and are not affected.

## 2. Goal and non-goals

### Goal

Run the module's `bundle install` (and everything after it) with **no
credential in the child environment**, by fetching the two private gems in a
harness-only step beforehand and serving them from a local gem repository.

### Non-goals

- **Not a full sandbox.** See §7 — a determined module can still reach the
  runner's own environment through the process table on Linux. This design
  removes the credential from the module's environment; it does not isolate
  the module from the runner process.
- **Not a change to the Docker or VM paths.** They already run harness-written
  scripts for the credentialed work.
- **Not a silent change.** The mode shipped off (§6), passed a canary, and was then
  made the CI default; the old path remains available as an opt-out.

## 3. Phase 0 spike results (2026-12-18)

Throwaway workflow on draft PR #49, run
[50393812644](https://github.com/puppetlabs/puppet-module-compat-harness/actions/runs/50393812644),
profiles `8-latest-maintained` (Ruby 3.2) and `9-latest-maintained` (Ruby 4.0),
module `puppet-cron`, unit lane.

| Question | Result |
|---|---|
| Fetch the private gems with a harness-only step | **Yes.** `gem fetch puppet -v <ver> --source https://forge-key:<key>@rubygems-puppetcore.puppet.com` downloaded `puppet` (8.22.4 / 9.1.5) and `facter` 4.22.0. |
| Serve them locally | **Yes.** `gem generate_index -d <dir>` plus `python3 -m http.server --bind 127.0.0.1` was read by Bundler as a source. |
| Real bootstrap, unmodified, against the local source | **Yes.** Setting only `PUPPET_CORE_SOURCE_URL=http://127.0.0.1:<port>` gave `Bundle complete!` with `puppet` and `facter` installed from it; all other gems resolved from rubygems.org. |
| Later stages | **Yes.** Guardrails passed; unit stage exited 0 on both majors. The one exit-1 stage was the existing "REFERENCE.md is outdated" docs warning, seen on normal runs too. |
| Module-visible credential | **None.** The runner step's environment held only a dummy value; the real secret existed only in the fetch step, before any module was cloned. |

Not tested by the spike: `file://` sources (only localhost HTTP), the
non-default mirror mode (`PUPPET_SPLIT_SOURCES=false`), modules that take the
dependency-recovery retry path, and any module other than `puppet-cron`.

## 4. Design

### 4.1 A new mode, on by default in CI

A single setting turns the mode on: `--isolated-bootstrap` on the runner,
forwarded by the composite action from an input `isolated-bootstrap`
(default `'true'`; the runner's own default stays off, so local runs are
unchanged). The runner workflows supply it from a `workflow_dispatch` input
(default `true`), falling back — for scheduled runs — to a repository variable
`PUPPET_ISOLATED_BOOTSTRAP`, falling back to `'true'`. To opt out, set the
variable to `false` or choose `false` on a dispatch.

It only has an effect for profiles with `gem_source_mode == 'private'`. For any
other profile it is a no-op. With the flag off, the code path is exactly today's.

### 4.2 Pipeline change (flag on)

```
Verify Auth (real key required, as today)
→ private_gem_repo:  fetch puppet + facter (key in THIS stage's env only)
                     generate_index
                     start local static server on 127.0.0.1:<free port>
→ Bootstrap:         env has NO credential variables (set to nil, per #48);
                     overlay source URL = http://127.0.0.1:<port>
→ stop local server  (immediately after bootstrap; module test stages never see it)
→ guardrails / tests as today
```

The runner process itself still holds the real key in its own environment —
the Docker build and VM install read it from there. Only the child
environments passed to bootstrap and later stages are credential-free.

### 4.3 Components

| Piece | Change | Existing-path impact |
|---|---|---|
| `lib/module_tester/private_gem_repo.rb` (new) | Fetch the gems, build the index, run the server, expose `url` and `stop`. Fetch stages run with the key in their own env and as `extra_secrets`. | None — new file |
| `lib/module_tester/runner.rb` | Parse `--isolated-bootstrap` (default false). When on and the profile is private: prepare the repo; build the bootstrap env without credential variables and strip secrets before bootstrap; pass the local URL to bootstrap; stop the server in `ensure`. | None when off |
| `lib/module_tester/bootstrap.rb` | Accept an optional `source_url:` override used instead of `ENV['PUPPET_CORE_SOURCE_URL']`. | None when not given |
| `lib/module_tester/guardrails.rb` | `enforce` accepts an optional `source_url:` so the private-source check expects the URL bootstrap actually used (the local one). Added during implementation; not in the original table. | None when not given |
| `lib/module_tester/classifier.rb` | New harness-error stage names for the repo stages: `private_gem_fetch`, `private_gem_fetch_facter`, `private_gem_index`, `private_gem_server`. | List additions only |
| `.github/actions/run-module-test/action.yml` | New input `isolated-bootstrap` (default `'false'`) forwarded as `--isolated-bootstrap`. | None when `'false'` |
| `compatibility-runner-puppet{8,9}.yml` | `workflow_dispatch` input `isolated_bootstrap`; pass `isolated-bootstrap` to every `run-module-test` call. | Default stays off |
| Docs | `architecture-flow.md` stage reference; `CLAUDE.md` configuration note | Docs only |

### 4.4 Decisions

- **Split-source mode only.** The mode requires `PUPPET_SPLIT_SOURCES=true`
  (the default): the overlay's `source '<url>' do ... end` block is what points
  only `puppet`/`facter` at the local repo. In mirror mode the local repo would
  shadow rubygems.org entirely and break resolution, so the runner fails fast
  with a clear stage instead.
- **`python3 -I -m http.server`, as spiked**, not a custom server (`-I`: Python's
  isolated mode, so the working directory and user site are never put on
  `sys.path`). Proven in the spike; `python3` exists on every CI runner. Missing
  `python3` is a clear harness error. A `file://` source is a possible later
  simplification, untested.
- **Readiness uses a nonce, not just "something answers":** before spawning the
  server the repo writes a random `.harness-nonce` file into the served
  directory, and the server only counts as ready when `GET /.harness-nonce` on
  `127.0.0.1:<port>` returns exactly that value. The port is chosen by binding
  and releasing a socket, so another process could take it in between; a foreign
  listener answering 200 to everything (wrong nonce) is rejected and the stage
  fails after the readiness timeout.
- **Repo location:** `<workspace>/.private-gem-repo` (outside any module
  directory). It is rebuilt for each module (a CI job runs one module, so this
  is one per run there); the server's own log is `<workspace>/.private-gem-server.log`.
- **How the key reaches `gem fetch`:** the credentialed source URL is placed in
  an env var (`PRIVATE_GEM_FETCH_SOURCE`) of the fetch stage only. The fetch runs
  inside a Ruby process that reads that variable itself and hands it to
  RubyGems in-process
  (`ruby -e 'require "rubygems/gem_runner"; Gem::GemRunner.new.run(["fetch", ARGV[0], "-v", ARGV[1], "--clear-sources", "--source", ENV.fetch("PRIVATE_GEM_FETCH_SOURCE")])' <gem> <version>`).
  The property is: **the credentialed URL is never an argv element of any
  exec'd process** (so it is not in `/proc/<pid>/cmdline` or `ps` output) and is
  not part of the echoed command. It is still in that one process's environment
  (`/proc/<pid>/environ`), readable only by same-user processes, for the
  duration of the fetch, before any module code exists. (An earlier draft used
  `sh -c 'exec gem fetch ... --source "$VAR"'`; the shell expanded the variable
  into the exec'd `gem`'s argv, which defeated the point.) `Gem::GemRunner`
  ends via `SystemExit`, which becomes the process's exit status. The URL is
  also passed as `extra_secrets` so `StageRunner` redacts it from output and
  logs. The index and server steps run with the same credential-free
  env as bootstrap (`Docker.strip_secrets_from_env!`).
- **Fetch is verified by file, not exit code:** `gem fetch` exits 0 even when
  the gem was not found or downloaded (observed on RubyGems 3.4.19), so a fetch
  stage that exits 0 without leaving exactly `<gem>-<version>.gem` (or a platform
  variant `<gem>-<version>-<platform>.gem`) behind is marked failed; a longer
  version such as `8.22.40` does not satisfy `8.22.4`.
- **`--clear-sources` (deviation from the spike):** the spike appended the
  private source to rubygems.org; the harness clears the default sources so
  `puppet`/`facter` can only come from the private source (no dependency
  confusion with a same-named public gem). Not yet exercised live; canary item.
- **Guardrail source check:** the existing `enforce_private_source` guardrail
  checks that the bootstrap output mentions the source URL. With the flag on it
  is given the local URL, since that is what bootstrap used.
- **Server lifetime:** only for the bootstrap stage, bound to `127.0.0.1`, on a
  free port chosen by the harness.
- **Failure of the repo step is a harness error**, never a module result.

## 5. What does not change

Docker and VM acceptance, the ledger, the dashboard, per-module results and the
classifier's treatment of module outcomes. With the flag off, nothing changes.

## 6. Rollout

1. **Land the flagged mode, off.** No behavior change anywhere.
2. **Canary:** dispatch both runners from the branch with `isolated_bootstrap`
   true, `lean=false` and a `modules_json` override (which also skips ledger
   commits) covering a spread of modules: Docker acceptance, VM acceptance,
   a module that takes the dependency-recovery path, a Gemfile with dynamic
   `puppet` declarations. Success: the same classification as a flag-off run for
   every module on both majors.
3. **Default flipped to on (2026-12-18)** directly in code after the canary
   passed, without waiting for a full-fleet run: the first nightly after the
   change is the full-fleet test. Rollback is the opt-out above or reverting the
   default (nine one-line `'true'`/`'false'` values — see `CLAUDE.md`). A module
   that fails only in this mode is a regression to investigate, not a reason to
   leave the credential exposed.
4. Removing the old (credentialed) path is a separate, later decision.

## 7. What this does not protect against

Removing the credential from the module's environment is not isolation from the
runner. On Linux a process can read other same-user processes' environments
through `/proc/<pid>/environ`, and the runner (and the job around it) holds the
key. A module that goes looking for it can still find it. This design closes the
direct paths (`ENV[...]` in a Gemfile, `spec_helper_acceptance.rb`, Rakefile
tasks); it does not close that one.

Closing it needs the module stages to run as a different user or in a
container without the key in any ancestor's environment — a larger change,
tracked as future work, not part of this design.

## 8. Risks and open questions

| # | Risk / question | Resolution |
|---|---|---|
| R1 | A module whose Gemfile needs a third gem from the private source | Overlay pins only `puppet`/`facter` today; revisit if the source's contents change |
| R2 | Dependency-recovery retry path (second `bundle install`) | Canary must include such a module |
| R3 | `python3` missing on a runner | Fail fast with a clear harness-error stage |
| R4 | Port collision or leftover server process | Free port chosen per run; server stopped in `ensure` and on every failure path |
| R5 | `gem fetch` platform-specific variants of `facter` | Spike fetched the ruby-platform gem fine on Linux; confirm in canary |
| R6 | `file://` source as a simpler alternative | Untested; optional later |
| R7 | Windows local development | Out of scope; CI is Linux |
| R8 | The server is stopped right after bootstrap, but `Gemfile.lock` and `Gemfile.puppetcore` still name the local URL. Later `bundle exec` should not touch the network (gems are installed), but a stage that re-resolves (e.g. a PDK-managed bundle) would hit a dead URL | Canary must include a PDK-path module and an acceptance module; if it bites, keep the server up through the unit stages instead |
| R9 | `gem fetch --clear-sources --source` not run live (spike used `--source` alone), and the fetch now runs through `Gem::GemRunner` in-process rather than the `gem` binary. Verified only against a local credential-less gem server (downloads into the cwd, exit 0 when not found), not the real private source | Canary |
