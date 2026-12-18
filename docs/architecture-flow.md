# Architecture Flow

This document describes how the Puppet Module Tester runs unit and acceptance
tests — from CI trigger through to result classification and reporting.

The runner is designed around a **per-module pipeline** that executes the same
sequence of stages for every module in the configured matrix, with a branching
point where unit and acceptance paths diverge.

**Two independent Puppet majors, one pipeline shape.** Since the dual-major
rollout (`docs/puppet-core-9-dual-major-support.md`), this same pipeline runs
twice over — once per Puppet major — as two self-contained trigger workflows,
[`compatibility-runner-puppet8.yml`](../.github/workflows/compatibility-runner-puppet8.yml)
and
[`compatibility-runner-puppet9.yml`](../.github/workflows/compatibility-runner-puppet9.yml).
Neither calls the other; each defines its own `prepare` → `test_unit`/
`test_acceptance` → `publish` job graph, with its own trigger, concurrency
group, and `puppet-major` input (`'8'` / `'9'`), and delegates the shared
prepare/publish logic to two composite actions —
[`.github/actions/prepare-test-matrix`](../.github/actions/prepare-test-matrix/action.yml)
and
[`.github/actions/publish-compatibility-results`](../.github/actions/publish-compatibility-results/action.yml)
— rather than a shared reusable workflow (a `workflow_call` reusable workflow
was tried and reverted: GitHub's Actions run page cannot correctly render a
matrix job's dynamic name in the left sidebar when the job is defined behind
a `workflow_call` boundary — composite actions never create a separate
job/check-run, so they don't hit that limitation). The diagram and stage
notes below describe **one caller's** pipeline; everything in them applies
identically to both majors except the profile(s) selected and the
`puppet-major` value threaded through `detect_changes.py` and
`classify_module_result.py` so each major reads and writes only its own
slice of `status/ledger.json` (`puppet_majors["8"]` / `["9"]`) — the two
majors' leanness and compatibility state never interact.

---

## End-to-End Flow

```mermaid
flowchart TD
    classDef datasource fill:#dbeafe,stroke:#2563eb,color:#1e3a5f
    classDef gemswap fill:#fef9c3,stroke:#ca8a04,color:#422006
    classDef isolation fill:#fce7f3,stroke:#be185d,color:#4a044e

    subgraph CI["GitHub Actions CI"]
        MJ[("modules.json<br/>defines all modules to test")]
        LG[("status/ledger.json<br/>last-known status per module")]
        T(["Trigger<br/>Schedule · Workflow Dispatch"])
        V["Validate modules.json<br/>against schema"]
        DC["Detect changes (lean matrix)<br/>detect_changes.py<br/>run_all? · include/skip per module"]
        BM["Build job matrix<br/>filtered by RUN_ALL + INCLUDE_IDS"]
    end

    subgraph Runner["Per-Module Runner  ·  one parallel job per matrix entry"]
        C["1 · Clone module repo"]
        D["2 · Discover capabilities<br/>& evaluate metadata.json"]
        A["3 · Verify gem source auth"]
        IB["3b · Isolated bootstrap repo (opt-in flag, private profiles)<br/>fetch puppet + facter · generate_index<br/>serve on 127.0.0.1 · API key only in the fetch stage"]
        B["4 · Bootstrap<br/>normalize Gemfile puppet/facter pins<br/>bundle install<br/>(flag on: no credential in env, local source)"]
        GC{"Gem conflict<br/>detected?"}
        BR["Patch Gemfile<br/>swap to Puppet Core gems<br/>bundle install retry"]
        G["5 · Enforce guardrails<br/>gem source · puppet version"]

        TM{"Test mode?"}

        subgraph UnitPath["Unit Test Path"]
            UP{"PDK<br/>available?"}
            PDK["pdk validate<br/>pdk test unit"]
            FE["Facter load-path enforcement<br/>RUBYOPT -I prepend<br/>(private source only)"]
            FP["fact_provider detection<br/>require probe"]
            RPB["runtime probe<br/>assert puppet gem == target"]
            Rake["bundle exec rake<br/>validate + spec / test"]
        end

        subgraph AccPath["Acceptance Test Path"]
            AK{"Puppet Core<br/>API key set?"}
            PR{"Provisioner?<br/>(per acceptance target)"}

            subgraph TwoStage["Two-Stage Docker Isolation Model"]
                S1["Stage 1 · Build SUT Image<br/>docker build — API key present here<br/>Installs Puppet Core agent<br/>Scrubs key from all image layers"]
                DM{"docker_mode?"}
                PAC["Pre-acceptance setup (optional)<br/>host commands run from module dir<br/>e.g. start GitLab · Squid containers<br/>writes ~/GITLAB_IP, ~/SQUID_IP"]
                S2S["Stage 2 · Run Tests (sshd)<br/>sshd as PID 1 — no systemd<br/>Secrets stripped from environment"]
                S2D["Stage 2 · Run Tests (systemd)<br/>systemd as PID 1 — privileged<br/>Secrets stripped from environment"]
            end

            subgraph VMPath["GCP VM Provisioning<br/>docs/vm-based-acceptance-testing.md"]
                PV["provision_vm<br/>POST provision service<br/>no credentials required — authorized by<br/>the calling GitHub run URL"]
                PVM["prepare_vm<br/>escalate litmus user → root via an<br/>ephemeral SSH key; litmus password<br/>discarded once this returns"]
                IPC["install_puppet_core_vm<br/>same install+scrub logic as Stage 1,<br/>piped over SSH — key never a<br/>subprocess argv element"]
                VSC["vm_setup_commands (optional)<br/>root shell commands over SSH on the<br/>VM guest — preconditions a container<br/>can't satisfy, e.g. a sysctl or a<br/>missing base-image package"]
                WFO["write_fact_overrides (optional)<br/>rewrites dotted BEAKER_FACTER_ overrides<br/>as a correctly-nested facts.d file —<br/>voxpupuli-acceptance's own writer can't<br/>nest a dotted fact path"]
                WSF["write_vm_setfile<br/>hypervisor: none · no secrets embedded"]
                MH{"target declares<br/>hosts[]?"}
                MPV["validate hosts / roles / rake task (nothing provisioned on failure)<br/>provision_many: N sequential single-VM requests,<br/>deduped by uuid (the service cannot batch);<br/>each uuid recorded for teardown as it is created"]
                MPR["per host: prepare_vm → install_puppet_core_vm →<br/>vm_setup_commands → write_fact_overrides<br/>(stage names suffixed _&lt;host&gt;)"]
                MCP["configure_peers<br/>internal IPs from the GCE metadata server →<br/>/etc/hosts + hostname on every host"]
                MSF["write_multi_host_setfile<br/>N hosts · per-host roles / ip / vm_ip / key<br/>+ new nodeset in module (if acceptance_rake_task)"]
            end
            PACG["Pre-acceptance setup (optional)<br/>same mechanism as the Docker path"]
            ACCVM["Run acceptance<br/>bundle exec rake beaker<br/>(or the target's acceptance_rake_task)"]
            TD["teardown_vm<br/>DELETE provision service — best-effort, one per uuid<br/>backed by the service's reaper + 3h VM TTL"]

            FOSS["FOSS Fallback<br/>Public puppet-agent — no API key needed<br/>bundle exec rake beaker"]
        end

        CL["Classify result"]
        RP["Write reports<br/>JSON · Markdown · Stage logs"]
        RS["Record module status<br/>classify_module_result.py"]
        WS["Write per-job summary<br/>render_module_job_summary.py"]
        UA["Upload artifact<br/>compatibility-&lt;id&gt;-&lt;lane&gt;"]
    end

    subgraph Publish["Publish Job  ·  runs after all parallel jobs"]
        DA["Download all artifacts<br/>pattern: compatibility-*<br/>(untrusted: top-level status file only,<br/>id from artifact name, fields validated)"]
        SM["Aggregate results<br/>summarize_module_statuses.py"]
        GS["Write GitHub Step Summary<br/>tables: unit · acceptance · metadata"]
        UL["Update status ledger<br/>update_ledger.py (merge + reconcile)"]
        RD["Render dashboard<br/>render_status_dashboard.py<br/>→ STATUS.md + KNOWN_COMPATIBLE.md"]
        CM["Commit ledger + generated docs<br/>push to current ref (GITHUB_TOKEN)"]
    end

    T --> V
    MJ --> V
    V --> DC
    LG --> DC
    DC --> BM
    BM -- "fan-out (parallel jobs)" --> C
    C --> D --> A --> B --> GC
    A -. "--isolated-bootstrap" .-> IB -.-> B
    GC -- "no conflict" --> G
    GC -- "conflict detected" --> BR --> G
    G --> TM

    TM -- unit --> UP
    UP -- yes --> PDK
    UP -- no --> FE --> FP --> RPB --> Rake
    PDK & Rake --> CL

    TM -- acceptance --> AK
    AK -- "yes — Puppet Core" --> PR
    PR -- "docker (default)" --> S1
    S1 --> DM
    DM --> PAC
    PAC -- "sshd (default)" --> S2S --> CL
    PAC -- "systemd" --> S2D --> CL
    AK -- "no — FOSS fallback" --> FOSS --> CL

    PR -- "gcp" --> MH
    MH -- "no (single image)" --> PV
    PV --> PVM --> IPC --> VSC --> WFO --> WSF --> PACG --> ACCVM --> CL
    MH -- "yes (multi-host)" --> MPV --> MPR --> MCP --> MSF --> PACG
    PV -.->|"always, ensure-wrapped"| TD
    MPV -.->|"every created uuid, even on partial failure or Interrupt"| TD

    CL --> RP --> RS --> WS --> UA
    UA -- "fan-in (all jobs complete)" --> DA
    DA --> SM --> GS --> UL --> RD --> CM

    class MJ,LG datasource
    class BR gemswap
    class IB isolation
    class S1,S2S,S2D,PV,PVM,IPC,WSF,TD,MPV,MPR,MCP,MSF isolation
    style TwoStage fill:#fdf2f8,stroke:#be185d,stroke-width:2px
    style VMPath fill:#fdf2f8,stroke:#be185d,stroke-width:2px
```

---

## Stage-by-Stage Notes

### CI: Prepare

| Step | What happens |
|------|--------------|
| Trigger | Fires on a nightly schedule or manual `workflow_dispatch` (with optional profile, `lean` toggle, and module override). |
| JavaScript action runtime | Workflow sets `FORCE_JAVASCRIPT_ACTIONS_TO_NODE24=true` so JavaScript-based actions run on Node 24 ahead of runner defaults. |
| Validate schema | `validate_modules_config.py` checks `config/modules.json` against the JSON schema before anything fans out. |
| Detect changes (lean matrix) | `detect_changes.py` decides which modules need testing this run, scoped to the calling workflow's own `PUPPET_MAJOR` (`'8'` or `'9'`) — every ledger read (`coverage_state`, staleness `tested_at`) comes from that major's own `puppet_majors[major]` slice, never the sibling major's. It sets `run_all` if a **material harness path** changed within the window, or on a manual dispatch with `lean=false`. Material paths are split into a shared list (`.github/actions/`, `lib/`, `bin/`, `scripts/`, `Gemfile*`, `profiles/`) plus the caller's **own** workflow file only (`compatibility-runner-puppet8.yml` for the 8 caller, the `puppet9` file for the 9 caller) — editing one major's caller file does not trip `run_all` on the other major's run. Otherwise it includes a module only if its (major-scoped) ledger status is **not green** (never-tested / unit-failing / acceptance-failing), it is **stale** (`> STALE_DAYS`, default 30), or it had an **upstream commit** on its ref within the window (GitHub commits API, shared across majors — a module's own upstream activity legitimately warrants retesting on every major). Any indeterminate signal (git failure, API error, non-GitHub host) **fails safe by including** the module. Writes `.tmp/change-decisions.json` (uploaded as the `change-decisions` artifact) and exposes `run_all` + `include_ids` as step outputs. Skipped when a `modules_json` override is supplied — the override runs verbatim. |
| Build matrix | `build_matrix.rb` expands the module list into **three** matrices (unit, Docker-provisioner acceptance, GCP-provisioner acceptance — one row per module × target), **filtered** to `INCLUDE_IDS` unless `RUN_ALL=true`. Each acceptance target's `provisioner` field (default `docker`) decides which matrix it lands in. Docker entries carry `docker_mode`, `setup_commands`; every acceptance entry (either provisioner) carries `install_puppetserver`, `pre_acceptance_commands`, and `beaker_env` from `modules.json`; GCP entries additionally carry `image` (or, for a multi-host target, `vm_hosts` in its place) and, when set, `acceptance_rake_task` — both are omitted otherwise so every existing row is byte-identical. It also emits `has_unit` / `has_acceptance` / `has_vm_acceptance` flags. |
| Empty-matrix gating | GitHub Actions treats an **empty matrix vector as a hard workflow error** (`Matrix vector 'module' does not contain any values`) rather than as zero combinations, so `test_unit`, `test_acceptance`, and `test_acceptance_vm` are each gated on the matching `has_*` flag from the matrix step. When the filter selects nothing for a given job, that job is skipped, `publish` reports a **NO-OP** run, and the workflow **succeeds**. |

### Per-Job Finalisation (end of every parallel job)

After the runner writes its outputs, each matrix job runs three additional steps before uploading its artifact:

| Step | Script | What it produces |
|------|--------|------------------|
| Record module status | `classify_module_result.py` | `module-status.json` — a compact status record (id, lane, class, compatibility state, metadata/dependency/documentation fields, plus `profile`, `puppet_core_version`, `puppet_major` — resolved from the profile, e.g. `8`/`9` — and `tested_at`) written into the job's output directory. |
| Write per-job summary | `render_module_job_summary.py` | A per-module section appended to `GITHUB_STEP_SUMMARY`, visible on the individual job page in GitHub Actions. |
| Upload artifact | `actions/upload-artifact@v5` | Uploads the entire output directory as `compatibility-<id>-<lane>` so the summarize job can collect it. |

### CI: Publish (fan-in)

The `publish` job runs after **all** unit, Docker-acceptance, and VM-acceptance jobs finish (`if: always() && needs.prepare.result == 'success'`, so it runs even when individual test jobs fail **or when any/all were skipped as a no-op**). It holds `permissions: contents: write` so it can commit status back to the repo, and the whole workflow uses a `concurrency` group so ledger commits on the same ref never race. It:

1. Downloads every `compatibility-*` artifact into `all-artifacts/` via `actions/download-artifact@v8`. Skipped on a no-op run, when there are no artifacts to fetch.
2. Runs `summarize_module_statuses.py`, which collects the validated status rows (see **Untrusted status data** below), sorts results by lane and module id, and writes a consolidated `GITHUB_STEP_SUMMARY` with:
   - A **Run mode** banner (full vs lean) and, when lean, a collapsible **Skipped** table listing each untested module and why (read from the `change-decisions` skip manifest). This makes a "nothing changed → nothing tested" run explicit in both the summary and the job log.
   - On a **no-op** run (no results collected *and* the skip manifest selected zero modules), a `Result: NO-OP` banner instead of the results tables — an empty table would otherwise read as zero coverage — plus a `Run result` notice annotation. Exit status stays 0.
   - A **Unit Compatibility** table (gating results).
   - An **Acceptance Compatibility** table (if any acceptance jobs ran).
   - Counters for clean / warning / failure across both lanes.
   - A metadata mismatch table for modules whose `metadata.json` does not declare support for the tested Puppet version.
3. Runs `update_ledger.py`, which **merges** this run's `module-status.json` records into the persistent `status/ledger.json` — grouped by `(module id, puppet_major)`, so each record lands in that module's `puppet_majors["8"]` or `["9"]` slice rather than colliding at the module level. It upserts only the modules that ran (absence never downgrades an entry), seeds `never-tested` per-major entries for any `modules.json` module not yet tracked on that major, and reconciles every entry's `disposition` against `config/modules.json` + `KNOWN_INCOMPATIBLE.md` / `KNOWN_DEPRECATED.md` — `disposition`/`deprecated` stay module-level (they describe whether/how a module is tested at all, not a per-major outcome). It also updates `puppet_majors[major].validated_versions` — a per-version compatibility history, refreshed on pass and retracted on failure for the major's current pin, so a version rolled past by a newer pin stays frozen at its last-confirmed state (see `docs/puppet-core-9-dual-major-support.md` §3.3). Both majors' `publish` jobs share one concurrency group (`compat-ledger-<ref>`) so their ledger commits never race, even though the two majors' matrix jobs run in parallel under separate concurrency groups.
4. Runs `render_status_dashboard.py`, which renders from the ledger, with `is_fully_compatible`/`coverage_state` evaluated **once per major** off each module's `puppet_majors[major]` entry — there is no combined pass/fail verdict across majors:
   - `STATUS.md` — the complete fleet dashboard: headline coverage counts and a per-major Unit + Acceptance + Versions column triple per module, retired/anomaly accounting, staleness flags at `STALE_DAYS` (default 30). Because it reads the accumulated ledger rather than one run's artifacts, the dashboard stays complete even when only a subset of modules is tested (see the lean-testing design), and even when only one major's caller has run recently.
   - `KNOWN_COMPATIBLE.md` — one file, one row per module, with a compatibility column per tested major (e.g. ✅ on 8, ❌ on 9 in the same row) listing every validated version for that major, not just the current one — a module never has to fully "graduate" on every major at once to be listed. Modules whose acceptance is `blocked`/`pending` are excluded (their acceptance was never exercised) for whichever major that applies to; `none` (no upstream acceptance) counts as full coverage on unit alone.
5. Commits `status/ledger.json`, `STATUS.md`, `KNOWN_COMPATIBLE.md`, and the generated `docs/available-acceptance-tests.md`, then pushes to the current ref using the default `GITHUB_TOKEN` (no PAT). Pushes made with `GITHUB_TOKEN` do not re-trigger the workflow.

> **Untrusted status data:** `module-status.json` is written by jobs that run untrusted module code, while `publish` holds `contents: write`, so nothing in those files is trusted. `ledger_lib.collect_status_rows` (used by both `summarize_module_statuses.py` and `update_ledger.py`) reads **only** `all-artifacts/<artifact>/module-status.json` — one level deep, never a recursive walk, and never a symlink or a file over 256 KiB. The module id, lane, and acceptance target are parsed from the matrix-assigned artifact name (`compatibility-<id>-unit`, `compatibility-<id>-acceptance-<target_id>`; `-diagnostics` duplicates are ignored), and a row whose embedded id/lane/target disagrees is rejected with a `::warning` annotation and not published. Every kept field is validated and the row is rebuilt from an allowlist: `class` must be `clean`/`warning`/`failure`; `puppet_major` must be a major declared in `profiles/puppet_profiles.json` (blank keeps the legacy default of 8); `puppet_core_version` must match a strict `N.N.N[-suffix]` regex; `tested_at` must parse, be at most 5 minutes in the future and at most 30 days old, and is normalized to `YYYY-MM-DDTHH:MM:SSZ`. Reads of the ledger (`update_ledger.py`, `render_status_dashboard.py`, `detect_changes.py`) go through `ledger_lib.sanitize_ledger_modules`, which drops malformed pieces with a warning instead of raising (and drops future-dated stamps, so a forged `tested_at` cannot make lean mode skip a module); `update_ledger.py` therefore also heals a ledger that was already poisoned. Strings that reach `STATUS.md` / `KNOWN_COMPATIBLE.md` / the step summary pass through `ledger_lib.md_escape`. Tests: `tests/test_status_input_validation.py`.

> **Shared helper:** `ledger_lib.py` provides the module-id derivation (identical to `build_matrix.rb`), the `modules.json` / KNOWN_* parsing, and the `is_fully_compatible` predicate (plus `record_validated_version`) used by both `update_ledger.py` and `render_status_dashboard.py` — one implementation so the two can never disagree on what counts as compatible.
>
> **One-time backfill:** `scripts/backfill_validated_versions.py` replays every historical ledger revision through the same predicate to populate `validated_versions` for modules that predate schema v3. Not part of the regular pipeline — run manually once per ledger.

### Shared Pipeline Stages (both test modes)

Each stage wraps a shell command via `StageRunner`. If a stage fails, the
pipeline **short-circuits** for that module — subsequent stages are skipped and
the result is classified immediately.

| Stage | Purpose |
|-------|---------|
| **Clone** | `git clone --depth 1` at the pinned ref. |
| **Discover capabilities** | Detects whether the module uses Vox-style rake vars (`uses_vox_vars`) and whether acceptance tests exist (`has_acceptance`). Also reads `metadata.json` to check declared Puppet version constraints. |
| **Verify auth** | Confirms that the required gem source (public or private Puppet Core) is reachable. An auth failure marks the result `inconclusive` immediately. |
| **Isolated bootstrap repo** _(opt-in, `--isolated-bootstrap`, private-source profiles only)_ | Runs between Verify auth and Bootstrap. Fetches `puppet` and `facter` from the private source with a harness-only step (`private_gem_fetch`, `private_gem_fetch_facter`; the API key is in those stages' environment only, is never an argv element of any exec'd process, and is redacted from their output), builds a gem index (`private_gem_index`), and serves the directory on `127.0.0.1:<free port>` with `python3 -I -m http.server` (`private_gem_server`, ready only once it serves a per-run nonce file). Bootstrap then runs with **no credential variables** (unset, not just empty) against that local URL, and the server is stopped immediately after bootstrap — module test stages never see it. Requires `PUPPET_SPLIT_SOURCES=true`; in mirror mode the runner fails fast with a failed `private_gem_server` stage and starts nothing. A failure of any of these stages is a `harness_error`. See [`isolated-bootstrap-design.md`](isolated-bootstrap-design.md). |
| **Bootstrap** | Normalizes module `Gemfile` runtime pins (`puppet`/`facter`) to the target profile version in the workspace clone, then runs `bundle install` into a local vendor path. If a Puppet Core gem version conflict is detected, the runner attempts an automatic Gemfile patch and retries once. |
| **Guardrails** | Asserts that the installed `puppet` gem matches the expected exact version, and (if configured) that no OpenVox alternative gems were resolved. |

### Unit Test Path

The runner prefers PDK when it is available on the agent **and** the module
does not use custom Vox rake variables. Otherwise it falls back to Rake.

| Adapter | Commands |
|---------|----------|
| PDK | `pdk validate --puppet-version <N>`, then `pdk test unit --puppet-version <N>` |
| Rake | Inspects `rake -T` output, then runs `rake validate` and `rake spec` (or `rake test`) if those tasks exist. |

For rake-based unit runs the adapter inserts a deterministic `fact_provider` stage between `validate` and `unit`. This stage runs a single isolated `bundle exec ruby -e "require 'facter'; require 'puppet'; ..."` inside the module's resolved bundle and parses `Gemfile.lock`, then records:

- `fact_provider` — `facter`, `openfact`, or `unknown` (which gem actually wins `require 'facter'`)
- `fact_provider_gem` — gem name and version (e.g. `facter@4.17.0`)
- `puppet_provider` — `puppet`, `openvox`, or `unknown` (which gem actually wins `require 'puppet'`)
- `puppet_provider_gem` — gem name and version for the runtime-resolved provider (for example `puppet@8.17.0`)
- `puppet_lockfile_provider` — lockfile-only summary (`puppet@<v>`, `openvox@<v>`, or both if dual-resolved)
- `gemfile_facter` / `gemfile_openfact` — versions present in `Gemfile.lock` (or `absent`)
- `detection_method` — `bundle_resolution`, `gemfile_lock_inference`, or `unknown`
- `puppet_detection_method` — `bundle_resolution` or `unknown`
- `facter_runtime_version` — the `Facter::VERSION` constant value reported by the loaded gem
- `puppet_runtime_version` — the `Puppet.version` value reported by the loaded runtime provider
- `enforcement` — `skipped`, `attempted`, `succeeded`, or `failed` (see Facter Load-Path Enforcement below)

This approach does not depend on tests actually exercising the Facter API, does not depend on `RUBYOPT`/env-var inheritance across `system()`-spawned rspec children, and is not defeated by `rspec-puppet`'s `facter_implementation = 'rspec'` stub layer.

If `fact_provider` resolves to **OpenFact** — or only the OpenFact gem is present in `Gemfile.lock` — the runner records `dependency_status = warning` with an explicit compatibility message. This indicates the unit run was not a definitive Perforce Puppet Core + Perforce Facter compatibility signal.

#### Facter Load-Path Enforcement

When `gem_source_mode` is `private` (Puppet Core profiles) and the resolved bundle contains **both** the `facter` and `openfact` gems, the adapter performs a best-effort enforcement step before the `fact_provider` detection stage:

1. It locates the installed `facter` gem's `lib/` directory via `bundle show facter`.
2. It prepends that path to the `RUBYOPT` environment variable (e.g. `RUBYOPT="-I/path/to/facter-4.17.0/lib"`).
3. This causes `require 'facter'` to resolve to the Perforce Facter gem instead of OpenFact in all subsequent stages (`validate`, `fact_provider`, `unit`), including child processes spawned by `rake spec` via `system()`.

The enforcement is **best-effort and non-failing**: if the facter gem path cannot be located, the pipeline continues without modification and the existing OpenFact warning fires as usual. The `enforcement` field in the `fact_provider` summary records the outcome.

After `fact_provider`, the adapter runs `unit_runtime_probe` (`bundle exec ruby -e ...`) to assert the runtime-resolved `puppet` gem exactly matches `PUPPET_GEM_VERSION` immediately before unit execution. This ensures module-defined Gemfile constraints cannot silently change the tested Puppet Core version.

### Acceptance Test Path

Acceptance tests run against a real OS, on one of two SUT **provisioners**
selected per acceptance target (`provisioner` in `modules.json`, default
`docker`; a target uses exactly one, never both — see
[`docs/vm-based-acceptance-testing.md`](vm-based-acceptance-testing.md) §6.1):

- **`docker`** (default) — a Docker container managed by
  [Beaker](https://github.com/voxpupuli/beaker). The target OS is defined by a
  **setfile** — a YAML file under `config/beaker/setfiles/` that declares the
  Docker image and platform string.
- **`gcp`** — a real VM provisioned on demand from Puppet DevX's GCP provision
  service, for modules a container cannot satisfy (kernel params, real init,
  reboot, SELinux LSM, etc.). No setfile; the target OS is a GCP `image`
  string, mapped to a Beaker platform by `Vm::PLATFORM_BY_IMAGE`
  (`lib/module_tester/vm.rb`). See the design doc for the full rationale.

#### Docker Container Modes

Each **Docker-provisioner** acceptance target can specify a `docker_mode` in
`modules.json` that controls how the SUT container runs (not applicable to
`gcp` targets — a VM is a real machine with a real init):

| Mode | PID 1 process | Use case | Tradeoffs |
|------|---------------|----------|-----------|
| `sshd` (default) | `/usr/sbin/sshd -D -e` | General modules that don't require systemd service management. Fast, portable, stable SSH. | Services managed by systemd (e.g. chronyd, firewalld) cannot start. |
| `systemd` | setfile `docker_cmd` (fallback `/sbin/init`) | Modules whose acceptance tests assert service running/enabled state. Container runs privileged with cgroup mounts. | Heavier, requires privileged container, may be less stable across CI kernels. |

Each Docker-provisioner target may also declare **`setup_commands`** — a list of shell commands appended to `docker_image_commands` in the generated Dockerfile during Stage 1 (SUT image build). This allows module-specific SUT preparation without affecting other modules or the global runner. A typical use case is disabling AppArmor for modules like `puppet-openldap` whose acceptance tests write LDAP databases to `mktmpdir` paths that the `slapd` AppArmor profile would otherwise block.

Any acceptance target (either provisioner) may also declare **`pre_acceptance_commands`** — a list of shell commands that run on the **host runner** (not inside the SUT) after the SUT is ready but before Beaker starts. Commands execute from the cloned module directory, so relative paths like `bash scripts/start-gitlab.sh` resolve correctly. Use this for modules whose acceptance tests require external services to be running — for example, `puppet-gitlab_ci_runner` starts a GitLab CE container and a Squid proxy, writing their IPs to `~/GITLAB_IP` and `~/SQUID_IP` so that `spec_helper_acceptance.rb` can read them at load time. Each command is tracked as a named stage (`pre_acceptance_setup_0`, `pre_acceptance_setup_1`, …) so failures are visible in the compatibility report; if any command fails the pipeline short-circuits before Beaker runs.

Any acceptance target may also declare **`beaker_env`** — a map of extra environment variables merged into the acceptance test environment before Beaker runs, for module-specific Beaker behaviour that a one-off host command can't achieve (host-command changes don't persist into the separate `acceptance` stage's own subprocess). For example, `puppet-swap_file`'s GCP target sets `BEAKER_FACTER_memory.system.total` so its swapfile-sizing logic doesn't size off a full VM's real memory.

A GCP-provisioner target may also declare **`vm_setup_commands`** — the VM-path equivalent of `setup_commands`, but run as root over SSH on the VM guest itself (not during image build, since a GCP VM has no build step) right after `install_puppet_core_vm` and before `write_fact_overrides`/`write_vm_setfile`. Use this for host-kernel or base-image preconditions neither a Docker container nor the module's own manifests can satisfy — `puppet-elasticsearch`'s GCP target sets `vm.max_map_count` via `sysctl` and installs `wget` (missing from the stock `rocky-linux-cloud/rocky-linux-9` image, needed by its `package_url` install path).

The `sshd` mode was chosen as the default because Beaker's built-in default
command (`service sshd start; tail -f /dev/null`) caused ECONNRESET loops in
non-systemd containers, and running sshd directly as PID 1 resolved that
instability.

#### Two-Stage Docker Isolation Model

When `PUPPET_CORE_API_KEY` is set, the runner uses a deliberate two-stage
design to ensure that the API key is **never exposed to untrusted module test
code**:

1. **Stage 1 — Build SUT Image** (`build_sut_image`): The runner invokes
   `docker build` with the key injected as a BuildKit secret. The Dockerfile
   installs the Puppet Core agent inside the image and then removes all
   credential-bearing repo config files in the **same layer**, so the key
   does not persist in the image history.

2. **Stage 2 — Run Tests** (`acceptance`): The runner writes a _clean_ setfile
   that references only the pre-built local image tag — no credentials
   anywhere. Before invoking Beaker, it strips `PUPPET_CORE_API_KEY`,
   `BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM`, `PASSWORD`, and `USERNAME`
   from the subprocess environment. Module test code runs with no access to
   any secret.

#### GCP VM Provisioning (`provisioner: gcp`)

The same "credential present only until the SUT is ready, stripped before
untrusted code runs" property, adapted for a real VM instead of a container.
Four stages run before the same `acceptance` stage used by the Docker path,
followed by best-effort teardown:

1. **`provision_vm`**: `ProvisionService` POSTs to the DevX facade — no
   credentials of any kind; authorization is server-side, keyed off the
   calling GitHub run URL. Returns a VM reachable only as a non-root `litmus`
   user with a service-issued, per-request password.
2. **`prepare_vm`** (four sub-stages: `prepare_vm_keygen`,
   `prepare_vm_wait_ssh`, `prepare_vm_escalate`, `prepare_vm_verify_root`):
   generates an ephemeral SSH keypair for this run only; retries for up to
   100s since a freshly-provisioned VM is not immediately reachable; uses
   the litmus password once to install the public half as a root-authorized
   key, then discards the password — it never reaches the `acceptance`
   stage or any env hash.
3. **`install_puppet_core_vm`**: runs the *same* install-and-scrub commands
   `Docker.puppet_core_agent_install_lines` defines for the Dockerfile path
   (shared, not duplicated), piped over SSH stdin with the API key
   interpolated directly into the script text — never a subprocess argv
   element on either host, so it cannot leak via `ps`.
4. **`vm_setup_commands`** (optional, `acceptanceTarget.vm_setup_commands`):
   runs a list of module-specific root commands over SSH on the VM guest
   itself, for preconditions neither a Docker container nor the module's own
   manifests can satisfy — e.g. `puppet-elasticsearch` needs
   `vm.max_map_count` pre-set (a host kernel sysctl) and `wget` installed
   (missing from the stock GCP image, needed by its `package_url` install
   path). Same SSH-as-root pattern as `write_fact_overrides` below, run one
   stage earlier so the precondition is in place before anything else.
5. **`write_fact_overrides`** (optional, two sub-stages: `read_fact_overrides`,
   `write_fact_overrides`): fixes a real gap in `acceptanceTarget.beaker_env`'s
   `BEAKER_FACTER_<fact.path>` mechanism. `voxpupuli-acceptance`'s own
   `Facts.write_beaker_facts_on` writes these as a **flat**, dotted-key
   external fact file (`{"memory.system.total": "..."}`) — Facter's external
   fact loader takes a JSON top-level key as a literal fact name and does not
   split on `.`, so a dotted override never reaches a module reading the
   nested `$facts['memory']['system']['total']`. Confirmed as a real,
   silent no-op against a live run (`puppet-swap_file`, Sept 2026): the
   module fell back to the VM's real memory and tried to build a swapfile
   larger than the VM's disk. When `beaker_env` contains a dotted
   `BEAKER_FACTER_*` key, `Vm#write_fact_overrides` reads the affected
   fact's real structure (`facter -j <name>`), deep-merges the override in
   (so untouched sibling values like `memory.swap.*` survive), and writes
   the merged result to a distinctly-named facts.d file — leaving
   `voxpupuli-acceptance`'s own (flat, functionally inert) file alone rather
   than trying to race or suppress it. A module with only flat
   `BEAKER_FACTER_*` overrides never triggers this — those already work via
   the existing mechanism.
6. **`write_vm_setfile`**: emits a Beaker setfile with `hypervisor: none`,
   the VM's IP, a reference to the ephemeral key's *path* (never its
   contents) — no secrets embedded — `roles: ['agent']` (mirrors
   `beaker-hostgenerator`'s own default; nothing else auto-adds it to a
   hand-written setfile, and specs that call
   `only_host_with_role(hosts, 'agent')` fail without it), and
   `trace_limit: 200` (Beaker defaults this to 10 — the number of trailing
   lines of a failed command's output embedded in a
   `Beaker::Host::CommandFailure` message; 10 is often just a cascade of
   downstream "Skipping because of failed dependencies" warnings, with the
   actual originating resource error pushed out of view above them).

Then `pre_acceptance_commands` and the `acceptance` stage run exactly as they
do for the Docker path, against `BEAKER_PUPPET_COLLECTION=preinstalled`. The
`acceptance` stage runs `bundle exec rake beaker` unless the target sets
`acceptance_rake_task` (e.g. `beaker:suites[default,harness-multihost]`), which
replaces it and also relaxes the "`beaker` task must exist" gate.
Finally **`teardown_vm`** issues `DELETE` against the provision service from
an `ensure` block, so it fires on every exit path — including a VM that only
got partway through setup. A failed teardown is not a harness or
compatibility concern; it falls back to the service's own run-status reaper
and hard 3-hour VM TTL. `provision_vm`, the three `prepare_vm_*` stages,
`install_puppet_core_vm`, `vm_setup_commands`, and
`read_fact_overrides`/`write_fact_overrides` are all classified as
harness-error stages (the multi-host branch's per-host variants too) (see Result Classification below) — an infrastructure
flake must never read as a module incompatibility.

##### Multi-host branch (`hosts[]`)

A GCP target may declare `hosts` (name, image, roles; at least two) **instead
of** `image` — see [`multi-host-acceptance-design.md`](multi-host-acceptance-design.md)
for the rationale and the Phase 0 measurements behind each step. With no
`hosts` key every target takes the single-VM stages above, unchanged.
`Adapters#prepare_gcp_acceptance_env` branches early to
`prepare_gcp_multi_host_env`, which runs, sequentially:

0. **Validation** (a failed `provision_vm` stage; nothing is provisioned): the
   schema is bypassed by `workflow_dispatch`'s `modules_json` override, so the
   runner re-checks that every host is an object whose `name` matches
   `\A[a-z][a-z0-9-]{0,62}\z` (names are unique), whose `roles` are a
   non-empty array of `\A[A-Za-z0-9_.-]+\z` strings, and whose `image` is a
   non-empty string with a Beaker platform mapping, that there are at least
   two hosts with exactly one `default`-role host. (A leading `-` in
   `acceptance_rake_task` is rejected earlier, in `run_acceptance`, for every
   provisioner: a failed `provision_vm` stage, or `build_sut_image` for
   docker.) Names reach a root bash
   heredoc, `hostnamectl`, setfile keys and `.stage-*.log` file names, so
   `Vm#configure_peers` / `#write_multi_host_setfile` re-check the name too.
1. **`provision_vm_<host>`** (`ProvisionService#provision_many`): one
   single-VM request per host. The service cannot batch — a two-VM request
   returns one VM listed twice — so each response is deduped by `uuid`, with a
   bounded retry when a duplicate comes back. If a later host fails, every host
   already created is still returned so it can be torn down. Each uuid is also
   handed to `run_acceptance`'s teardown list through an `on_provisioned`
   callback the moment its VM exists, so a cancelled job (an `Interrupt` /
   `SignalException`, not a `StandardError`) mid-loop still tears down the
   hosts created so far. A host returned without a uuid cannot be torn down and
   fails the stage.
2. **Per host**, using the unchanged single-VM methods through `Vm#for_host`
   (which only appends `_<host>` to each stage name so reports and
   `.stage-*.log` files stay distinct): `prepare_vm_*_<host>`,
   `install_puppet_core_vm_<host>`, `vm_setup_commands_<host>` (the same
   `vm_setup_commands` run on every host), `read_fact_overrides_<host>` /
   `write_fact_overrides_<host>` (dotted `BEAKER_FACTER_<a.b>` entries of
   `beaker_env`, written on every host exactly as in the single-VM path).
3. **`configure_peers_ip_<host>` / `configure_peers_<host>`** (`Vm#configure_peers`):
   each VM's **internal** address is read from the GCE metadata server over
   SSH (the service only returns the external NAT `uri`, over which only SSH
   is open), then every host gets a harness-owned `/etc/hosts` block mapping
   every setfile name to its internal address, and its hostname is set to its
   own setfile name. Beaker's SSH keeps using the external `uri`. The internal
   addresses (strict IPv4 only) are handed on to the setfile writer.
4. **`write_multi_host_setfile`**: one `HOSTS` entry per host (platform, `ip`
   = external `uri`, `vm_ip` = internal address from step 3 for specs that
   compare it to interface addresses, `roles` exactly as configured, per-host
   key *path*, `hypervisor: none`).
   When the target sets `acceptance_rake_task` the same file is also written to
   `spec/acceptance/nodesets/harness-multihost.yml` in the cloned module —
   SIMP's `beaker:suites` rake task selects its own nodeset and ignores
   `BEAKER_SETFILE`. The harness never overwrites an existing upstream file; if
   that path exists — or is a symlink, dangling or not — the stage fails. The
   module is untrusted, so the nodesets directory must also resolve (via
   `File.realpath`) inside the module, checked before any directory is created,
   and the file is created with `O_EXCL` (plus `O_NOFOLLOW` where available).
   A symlinked `nodesets` directory pointing inside the module still works.
5. `acceptance`, then **`teardown_vm`** once per created uuid (all attempted,
   even if one fails).

`configure_peers_*`, `write_multi_host_setfile`, `multi_host_setup` (an
unexpected exception during setup) and every `<stage>_<host>` form of the
per-VM harness stages are classified as harness errors.

#### FOSS Fallback

When no API key is present, the runner sets `BEAKER_PUPPET_COLLECTION` to the
appropriate `puppet<N>` collection name and Beaker installs the public
`puppet-agent` package from `yum.puppet.com` (capped at 8.10.0, the last FOSS
release).

### Result Classification

After all stages complete, the `Classifier` assigns one of these states:

| State | Meaning |
|-------|---------|
| `compatible` | All stages passed; metadata declares support for the target Puppet version. |
| `conditionally_compatible` | Tests passed but one or more soft checks raised a warning (see overrides below). |
| `not_compatible` | One or more test stages failed with no applicable override. |
| `inconclusive` | Auth failure, missing acceptance stage, or empty stage list — result cannot be trusted either way. |
| `harness_error` | A bootstrap or infrastructure stage failed (clone, bundle, docker build, etc.) — the test never ran. |

#### Classification precedence (unit mode)

The classifier evaluates conditions in this order, stopping at the first match:

1. Auth status is not `ok` → **`harness_error`**
2. Any harness stage failed (`clone`, `bundle_config_*`, `bootstrap`, `bootstrap_dependency_patch`, `bootstrap_puppet_core_retry`, `private_gem_fetch`, `private_gem_fetch_facter`, `private_gem_index`, `private_gem_server`, `build_sut_image`, `rake_tasks`, `pdk_version`, `provision_vm`, `prepare_vm_keygen`, `prepare_vm_wait_ssh`, `prepare_vm_escalate`, `prepare_vm_verify_root`, `install_puppet_core_vm`, `vm_setup_commands`, `read_fact_overrides`, `write_fact_overrides`, and for multi-host targets `configure_peers`, `write_multi_host_setfile`, `multi_host_setup` plus the `_<host>`-suffixed forms of the per-VM stages) → **`harness_error`**
3. Any non-bootstrap stage failed → **`not_compatible`** _(subject to downgrade overrides — see below)_
4. Metadata reports the Puppet version as unsupported **and** `metadata_mode=fail` → **`not_compatible`**
5. Metadata reports unsupported version (warn mode) → **`conditionally_compatible`**
6. Dependency status is `warning` → **`conditionally_compatible`**
7. Documentation status is `warning` → **`conditionally_compatible`**
8. No stages ran → **`inconclusive`**
9. Otherwise → **`compatible`**

Dependency warnings can come from either Gemfile conflict recovery or OpenFact detection by the `fact_provider` stage.

For **acceptance mode** the logic is simpler: if the `acceptance` stage is absent the result is `inconclusive`; otherwise a passing stage is `compatible` and a failing one is `not_compatible` — except when the stage output shows a Beaker/net-ssh infrastructure fault at spec-load time, which is **`harness_error`** (see below). This is why the VM path's infrastructure stages must be checked at step 2, before this step is ever reached — otherwise a provisioning failure (no `acceptance` stage recorded) would misclassify as `inconclusive` rather than `harness_error`. Note `teardown_vm` is deliberately **not** in the harness-stage list at step 2: a failed teardown is a best-effort concern backed by the provision service's own reaper and 3-hour VM TTL, not a harness or compatibility signal.

**Acceptance spec-load infrastructure errors.** `Classifier.infra_spec_load_error?` reclassifies a failed `acceptance` stage as `harness_error` only when all of these hold: the output contains `No examples found` (no example ran); every `An error occurred while loading ...` block raised `ArgumentError`/`NoMethodError`/`LoadError` after a `Failure/Error:` line, with the topmost backtrace frame inside a `beaker`, `beaker-rspec` or `net-ssh` gem (not the module's own files); and each block's backtrace passes through `configure_beaker` or beaker-rspec's `validate`. Anything else — a module spec's own load error, an error raised from module code, or failures from examples that ran — stays `not_compatible`. Motivating case: a harness-written setfile option (`ssh.paranoid`) that net-ssh 8.x rejects with `ArgumentError`, which made every module's spec load fail before any test ran. Tests: `ruby tests/test_classifier.rb`.

#### Downgrade overrides

Certain known-good failure patterns are recognised and reclassified before the classifier runs. The failing stage is patched to `passed` and a warning record is injected instead, so the final state becomes `conditionally_compatible` rather than `not_compatible`.

| Override | Trigger condition | Reclassified as |
|----------|-------------------|-----------------|
| **Puppet 8.12 `server` setting default change** | Unit stage fails; output contains both `"server"=>"puppet"` and `"server"=>""` and there is exactly one `::error` in the output. Caused by the Puppet Core 8.12 breaking change that changed the `server` setting default from `"puppet"` to `""`. | `dependency_status = warning` → stage patched to `passed` → final state `conditionally_compatible` |
| **Stale `REFERENCE.md`** | Validate stage fails; output contains `REFERENCE.md is outdated`. The module's reference documentation is out of date but this is not a runtime compatibility failure. | `documentation_status = warning` → stage patched to `passed` → final state `conditionally_compatible` |
| **Gemfile dependency conflict (recovery)** | Bootstrap fails with a Puppet Core gem version conflict. The runner patches the Gemfile to add Puppet Core-compatible constraints and retries `bundle install` once. If the retry succeeds, bootstrap is marked `passed` and `dependency_status = warning` is set. | `dependency_status = warning` → bootstrap patched to `passed` → final state `conditionally_compatible` |

### Reporting

`Reporting` writes three outputs per run into the configured output directory:

- `compatibility-report.json` — full structured result for every module.
- `compatibility-summary.md` — human-readable Markdown table.
- `artifacts/<module-id>/` — per-stage `.log` files copied from the workspace.
