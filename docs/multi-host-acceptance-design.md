# Design: Multi-Host Acceptance Testing (GCP VM Topologies)

**Status:** Proposed — no implementation yet. Phase 0 spike complete (2026-12-18): GCP multi-host is viable; see §4.5.
**Author:** (harness maintainers, via planning discussion with Claude Code)
**Date:** 2026-12-18
**Branch:** `multi-host-acceptance`
**First target module:** `simp/nfs` (issue #13)

**Builds on:** [`docs/vm-based-acceptance-testing.md`](vm-based-acceptance-testing.md)
(the GCP provision-service path this design extends). It does not change the
ledger, the lean matrix or the dual-major model — see §6.

---

## 1. Motivation

The harness's priority is community modules whose metadata claims OpenVox but
not Puppet. Three open issues queue SIMP modules that are strong fits and are
blocked on topology, not on OS:

| Issue | Module | Declares | Blocker |
|---|---|---|---|
| #13 | `simp/nfs` | `openvox` | 3-host nodeset (`nfs_server`, `nfs_server2`/server-and-client, `nfs_client`) |
| #12 | `simp/rsync` | `puppet` | functional suites skip unless `hosts.count >= 2` |
| #11 | `simp/sssd` | `openvox` | Vagrant nodesets; `ad` suite needs a Windows AD server (stays blocked); `ds389`/`ldap` suites need extra hosts |

`puppet-vault_lookup` shares the same root cause (a fixed multi-role topology),
though its real unlock is multi-container Docker with ordered image builds — a
different mechanism, out of scope here (§2).

Until the harness can run more than one SUT per job, these modules can only be
onboarded as `acceptance: blocked`, which the dashboard's
`is_fully_compatible()` gate deliberately excludes from `KNOWN_COMPATIBLE.md`.

### Why `simp/nfs` first

It is the strongest fit for the priority (OpenVox-only metadata) and the
hardest topology (3 hosts). NFS server and client exercise kernel services
(`nfsd`, `rpcbind`, real mounts), so it cannot run in a Docker container — it
needs the VM path. If the design handles `nfs`, `rsync`'s 2-host case follows
at lower cost.

## 2. Goals and non-goals

### Goals

- A **new mode** layered on the existing GCP VM path: a target declares N hosts
  instead of one image.
- **Zero behavior change** for every existing target. With no `hosts` key,
  every module takes exactly today's code path.
- Reuse the existing per-VM pieces unchanged: `Vm#prepare_vm`,
  `Vm#install_puppet_core_vm`, `Vm#run_vm_setup_commands`, `ProvisionService#teardown`.
- No ledger schema change; no change to how results are classified.

### Non-goals

- **Not multi-container Docker.** `puppet-vault_lookup` needs ordered image
  builds (`COPY --from=certs:latest`) and a live Puppet Server. That is a
  separate design.
- **Not Windows hosts.** `simp/sssd`'s `ad` suite stays blocked.
- **Not heterogeneous OS matrices.** Hosts in a topology may name different
  images, but the first target uses one OS (Rocky 9) throughout.
- **Not speculative capability.** Anything not proven necessary by a live run
  is not built (see §9, Phase 3).

## 3. What `simp/nfs` requires

Verified against the upstream repository (`simp/pupmod-simp-nfs`):

- `spec/acceptance/nodesets/default.yml` defines three hosts, with roles the
  specs query by name via `hosts_with_role`:

  | Host (upstream) | Roles |
  |---|---|
  | `alma9-server` | `default`, `master`, `server`, `nfs_server`, `nfs_server_and_client`, `el9` |
  | `alma9-server2` | `nfs_server`, `nfs_server_and_client`, `el9` |
  | `alma9-client` | `nfs_client`, `el9` |

- Suites under `spec/acceptance/suites/`: `default`, `krb5`, `stunnel`. This
  design targets **`default` only**. `krb5` and `stunnel` need extra hiera,
  a KDC and TLS setup and are deferred.
- `suites/default/nodesets` is a **symlink** to `spec/acceptance/nodesets`.
- The `default` suite's specs reboot hosts (`verify_reboot: true`). Beaker's
  own `Host#reboot` handles the SSH reconnect (the `puppet-selinux` precedent,
  `vm-based-acceptance-testing.md` §7.5).
- `spec_helper_acceptance.rb` calls `install_puppet` (simp-beaker-helpers)
  unless `ENV['BEAKER_provision'] == 'no'`, then `fix_errata_on`,
  `copy_fixture_modules_to(hosts)` and `run_fake_pki_ca_on(default, hosts, …)`.
- `Gemfile`'s `:system_tests` group depends on `simp-beaker-helpers (~> 3.1)`.

## 4. Findings that shape the design

These are the non-obvious facts established while planning. Findings 2-3 come
from reading upstream source and have **not** yet been confirmed by a live run.

### 4.1 Provisioning model is one VM per call — **confirmed by spike**

`ProvisionService#provision(image, run_url:)` sends one image and returns the
first target of the returned inventory. **Spike result:** a request with two
`VMs` entries returns HTTP 200 but provisions **one** VM, listed **twice** in
`ssh_nodes` with the same `uri` and `uuid`. Batching does not work. A consumer
must therefore provision N times sequentially **and deduplicate by `uuid`** —
naively trusting the target count would configure one machine as two hosts.

### 4.2 `beaker:suites` overrides the harness's setfile

SIMP's rake task (`beaker:suites[suite,nodeset]`, in simp-beaker-helpers
`lib/simp/rake/beaker.rb`) sets `ENV['BEAKER_setfile'] = nodeset_yml` itself,
picking the file from the suite's `nodesets/` directory. The harness's
`BEAKER_SETFILE` environment variable is therefore ignored for SIMP modules.

The existing gate (`tasks.include?('beaker')`, then `rake beaker`) is also
wrong for these modules: the runnable entry point is `beaker:suites`.

**Resolution:** the harness writes its generated setfile as a **new** file in
`spec/acceptance/nodesets/` (e.g. `harness-multihost.yml`) and invokes
`rake "beaker:suites[default,harness-multihost]"`. No upstream file is
overwritten. The rake task and nodeset name are per-target config (§5).

### 4.3 `install_puppet` raises on `preinstalled`

On the VM path the harness sets `BEAKER_PUPPET_COLLECTION=preinstalled`.
simp-beaker-helpers' `get_puppet_install_info` raises unless the collection
matches `(puppet|openvox)\d+`, so calling `install_puppet` would fail.

**Resolution:** `nfs`'s spec helper skips `install_puppet` when
`BEAKER_provision == 'no'`. Setting that through the existing per-target
`beaker_env` needs no harness code. **Unverified:** what else
`BEAKER_provision=no` changes inside beaker-rspec (e.g. whether it skips
validate/configure steps the suite relies on). A live run decides this.

### 4.4 Networking — **resolved by spike (see §4.5)**

For NFS the hosts need to talk on 2049/111 (and mountd ports); SIMP's specs
also use `host_networks(hosts[0])` for trusted nets. The spike established
that VMs share a VPC and can reach each other on **internal** addresses only;
the `uri` the service returns is the external NAT address, which is not usable
for peer traffic.

GCP VPCs also do not support multicast/broadcast (see
`vm-based-acceptance-testing.md` §9) — not an NFS problem, but a standing
constraint on any future multi-host module.

### 4.5 Phase 0 spike results (2026-12-18)

Throwaway workflow on a `pull_request` run of this branch (draft PR #46);
second run valid, first run invalidated by the duplicate-VM finding in §4.1.
Image `rocky-linux-cloud/rocky-linux-9`.

| Question | Result |
|---|---|
| Batch two VMs in one request (R3) | **No.** Returns 1 distinct VM listed twice. Provision sequentially; dedupe by `uuid`. |
| Shared network (R1) | **Yes.** Both VMs on `projects/1079112402178/networks/devvpc1`, zone `us-west1-c`, internal addresses `10.217.0.29` and `10.217.0.30` (each a `/32` on `eth0`). |
| VM-to-VM on internal IPs | **Open:** TCP 22, 2049, 111, 20048 (with `nc` listeners on B, A→B); ICMP ping works (~0.7 ms). B→A on 22 open. |
| VM-to-VM on external (`uri`) IPs (R2) | **Not usable.** Only TCP 22 is open; 2049/111/20048 closed; ICMP fails. The `uri` is external NAT, so peers must use the **internal** IP. |
| Where to get the internal IP | The GCE metadata server on each VM: `http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/ip` (header `Metadata-Flavor: Google`). The service's response does not carry it. |
| Host firewall | `firewalld` is `active` on the stock Rocky 9 image, yet the test ports were open from the peer. SIMP's modules manage the firewall themselves, so this still needs a Phase 3 check. |
| Python / nc | `python3` present; `nmap-ncat` installs via `dnf`. |
| Teardown | Both uuids tore down with HTTP 200. |

Consequences for the design: `configure_peers` (§5.4) must read each VM's
internal IP from the metadata server over SSH and write `/etc/hosts` with those
addresses; Beaker's SSH still uses the external `uri`.

## 5. Design

### 5.1 New mode: `hosts` on a `gcp` target

A target declares a topology **instead of** a single `image`:

```json
{
  "name": "el9-gcp-3host",
  "provisioner": "gcp",
  "hosts": [
    { "name": "nfs-server",  "image": "rocky-linux-cloud/rocky-linux-9",
      "roles": ["default", "master", "server", "nfs_server", "nfs_server_and_client", "el9"] },
    { "name": "nfs-server2", "image": "rocky-linux-cloud/rocky-linux-9",
      "roles": ["nfs_server", "nfs_server_and_client", "el9"] },
    { "name": "nfs-client",  "image": "rocky-linux-cloud/rocky-linux-9",
      "roles": ["nfs_client", "el9"] }
  ],
  "acceptance_rake_task": "beaker:suites[default,harness-multihost]",
  "beaker_env": { "BEAKER_provision": "no" }
}
```

Design choices:

- **No new `provisioner` value.** The CI matrix split (`acceptance_matrix` vs
  `vm_acceptance_matrix`), the ledger's per-target model and the dashboard all
  key off `provisioner` and `target.name`. A `hosts` key leaves all of them
  untouched; a multi-host target is just a GCP target with a richer SUT.
- **`image` and `hosts` are mutually exclusive.** Enforced in the schema's
  existing `if/then/else` on `provisioner`.
- **Explicit hosts, not parsed from the upstream nodeset.** Upstream's nodeset
  is ERB-templated and carries Vagrant/Alma specifics. Mirroring host names
  and roles in `modules.json` is simpler and deterministic. Roles must match
  what the specs query.
- **`acceptance_rake_task` is per-target and optional.** Default stays
  `rake beaker`, so no existing module changes.

### 5.2 Changes by file

| File | Change | Existing-module impact |
|---|---|---|
| `config/modules.schema.json` | Add `hosts[]` (name, image, roles), `acceptance_rake_task`; make `image` / `hosts` exclusive | None — additive |
| `scripts/validate_modules_config.py` | Cross-field checks if the schema cannot express them (unique host names, ≥2 hosts, exactly one `default`-role host) | None |
| `scripts/build_matrix.rb` | Emit `vm_hosts`, `acceptance_rake_task` on VM matrix entries | None — omitted/empty when unset |
| `.github/actions/run-module-test/action.yml` | New inputs `vm-hosts`, `acceptance-rake-task`; forward as `--vm-hosts JSON`, `--acceptance-rake-task` | None — default empty |
| `lib/module_tester/runner.rb` | Parse `--vm-hosts`, `--acceptance-rake-task`; defaults `[]` / `nil` | None |
| `lib/module_tester/provision_service.rb` | New `provision_many(images, run_url:)` → `[hosts, stages]`; N sequential calls deduped by `uuid` (batching does not work, §4.1); returns every host already created if a later one fails | New method; `provision` untouched |
| `lib/module_tester/vm.rb` | New `write_multi_host_setfile(hosts_with_keys, platforms, internal_ips: nil)`; new `configure_peers` (see §5.4) | New methods only |
| `lib/module_tester/adapters.rb` | One early branch in `prepare_gcp_acceptance_env`: `return prepare_gcp_multi_host_env(...) if @options[:vm_hosts].any?`. Teardown in `run_acceptance` generalizes from one uuid to a list. Acceptance command honors `acceptance_rake_task`. | Single-VM path code is not edited; teardown variable change is covered by regression tests (§8) |
| `docs/vm-based-acceptance-testing.md` | Revise the "Not multi-node" non-goal to point here | Docs only |
| `docs/architecture-flow.md` | Add the multi-host branch to the stage reference | Docs only |

### 5.3 Pipeline (multi-host branch)

```
validate hosts/roles/rake task  (before anything is provisioned; §5.3.1)
provision_many → for each host:
    prepare_vm (ephemeral root key, per host)
    install_puppet_core_vm
    run_vm_setup_commands        (reused unchanged; same commands on every host in v1)
    write_fact_overrides         (reused unchanged; dotted BEAKER_FACTER_* from beaker_env)
→ configure_peers                (/etc/hosts + hostnames across all hosts)
→ write_multi_host_setfile       (N hosts, per-host roles/ip/key)
→ write harness nodeset into module's spec/acceptance/nodesets/
→ run acceptance_rake_task
→ teardown every provisioned uuid (best-effort, always, including partial failure)
```

Per-host stages are named with the host name (e.g. `prepare_vm_nfs-client`)
so the report shows which host failed. Per-host prep runs sequentially in v1;
parallelizing is an optimization only if wall-clock proves a problem.

#### 5.3.1 Input validation and hardening

The schema checks the same rules, but `workflow_dispatch`'s `modules_json`
override bypasses it and the module under test is untrusted, so the runner
does not rely on it:

- **Before provisioning** (a failed `provision_vm` stage, no VMs created): each
  host is an object; there are at least two hosts and exactly one has the
  `default` role (Beaker needs exactly one default host; the Python validator
  checks the same); `name` matches `\A[a-z][a-z0-9-]{0,62}\z` and is unique
  (names reach a root bash heredoc, `hostnamectl`, setfile keys and the
  `.stage-<stage>_<name>.log` path); each role matches `\A[A-Za-z0-9_.-]+\z`;
  `image` is a non-empty string with a `Vm::PLATFORM_BY_IMAGE` mapping. The
  schema's rake-task pattern requires a non-dash first character, and
  `validate_modules_config.py` re-checks names, roles and the task with
  `fullmatch` because Python's `$` accepts a trailing newline.
- **`acceptance_rake_task`, every provisioner** (`run_acceptance`, before the
  provisioner branch; nothing is provisioned or built): when set, it must not
  start with `-` (rake would parse it as an option). A bad value is a failed
  `provision_vm` stage (gcp, single- or multi-host) or `build_sut_image` stage
  (docker), both harness errors.
- **Defense in depth:** `Vm#for_host` (raises `ArgumentError`),
  `Vm#configure_peers` (fails the stage, no SSH) and
  `Vm#write_multi_host_setfile` (raises) re-check each name.
- **Harness nodeset write** (`write_harness_nodeset`): refuse when the path
  exists *or is a symlink* (`File.exist?` is false for a dangling link, which a
  write would follow out of the module); require the nodesets directory (or its
  nearest existing ancestor, before `mkdir_p`) to resolve inside
  `File.realpath(module_dir)` — a symlinked `spec/acceptance/nodesets` pointing
  inside the module, as in SIMP's layout, is fine, one pointing outside is
  refused; create the file with `O_WRONLY|O_CREAT|O_EXCL` plus `O_NOFOLLOW`
  where the platform defines it. Any failure is a failed
  `write_multi_host_setfile` stage and the VMs are still torn down.

### 5.4 Peer configuration

Beaker's `hypervisor: none` does not give hosts working names for each other.
The harness writes `/etc/hosts` entries on every host (using the address peers
must use — see §4.4) and sets each host's hostname to match its setfile name,
in a dedicated `configure_peers` stage. This is deterministic and independent
of whatever beaker-rspec does or skips under `BEAKER_provision=no`.

`configure_peers` also returns the internal addresses it read (host name ->
IPv4), and the setfile writer records each as `vm_ip` on its host entry
(`write_multi_host_setfile(..., internal_ips:)`). `ip` stays the external `uri`,
which is what Beaker's SSH uses; `vm_ip` exists for specs that match
`host['vm_ip'] || host['ip']` against the addresses facter reports on the
host's own interfaces (simp/nfs's `internal_network_info`) — the external NAT
address is never on an interface, so without `vm_ip` that helper returns nil
and the specs fail at load. The address comes from a remote metadata response,
so it must be a strict IPv4 literal (octets 0-255, no leading zeros):
`configure_peers` fails its `configure_peers_ip_<host>` stage on anything else
and the writer raises `ArgumentError` (a failed `multi_host_setup` stage) as
defense in depth. With no `internal_ips` the `vm_ip` key is omitted and the
file is unchanged; the single-VM setfile never has it.

### 5.5 Teardown and cost

- `provision_many` returns all created uuids even on partial failure, so a
  failure on host 3 still tears down hosts 1-2. It also reports each new host
  through an `on_provisioned` callback as soon as it exists; the adapter
  appends the uuid to the list `run_acceptance`'s `ensure` tears down, so a
  cancelled job (`Interrupt`/`SignalException`, which `rescue StandardError`
  does not catch) mid-provisioning or mid-prep still tears down every VM
  created so far. Teardown stays per-uuid best-effort: one failure does not
  skip the rest. A host returned without a uuid cannot be torn down and is a
  failed `provision_vm` stage. The single-VM path does the same: its image ->
  platform lookup happens before provisioning (an unmapped image provisions
  nothing) and its uuid is recorded right after a successful provision.
- Teardown stays best-effort and non-classifying (see
  `vm-based-acceptance-testing.md` §9); the service's run-status reaper and
  3-hour TTL remain the backstop.
- A 3-host job costs roughly 3× a single-VM job and reboots repeatedly. The
  job timeout and the 3-hour TTL must be checked against the suite's runtime
  during Phase 3.

### 5.6 Failure diagnostics

Evidence for a live run (`simp/nfs`, run 50415202263): a `puppet apply` hung
after a reboot until the 5400s stage timeout, the logs ended at "Applying
configuration version", and the VMs were already torn down, so their state was
unknowable. When the `acceptance` stage fails or times out (never on success),
`run_acceptance` now collects diagnostics from every prepared VM before its
`ensure` tears them down (the single-VM GCP path does the same, as `diag_vm`).

- **Ordering.** `StageRunner#run_stage` enforces the timeout with
  `Timeout.timeout` around `Open3.popen2e`, whose block form closes the pipes
  and *joins* the child (it never signals it). So by the time `run_stage`
  returns, the direct `bundle exec rake` child has exited, though descendants
  such as its ssh sessions may linger. Diagnostics start after that and use
  their own fresh ssh connections, so they depend on nothing the Beaker/rspec
  process holds.
- **Commands.** `Vm::DIAG_COMMANDS`: hardcoded, read-only constants (uptime,
  `systemctl --failed` / `list-jobs`, the newest 60 processes, `journalctl`
  warnings plus the nfs/rpcbind/firewalld units, nfs mounts, `exportfs -v`,
  `firewall-cmd --list-all` when present, `dmesg` tail). Nothing comes from
  config or module content; the host name is re-validated like everywhere else.
  Each runs as `root` over the host's per-host key and external address, wrapped
  in a remote `timeout 10`, with a 25s hard local limit.
- **Bounds.** At most 60s of wall clock per host (a command is not started with
  less than 5s left); hosts run one after another, each independent, so a dead
  host costs at most its own budget. If the first command cannot connect (ssh
  exit 255) or times out, the host is recorded as unreachable and the rest are
  skipped. The local runner (`Vm#run_diagnostic_command`) TERMs then KILLs a
  hung ssh and always reaps it, unlike `run_stage`.
- **Output.** One stage per host, `diag_<host>`: `passed` if the host answered
  (each command's exit code is in the output), `failed` if unreachable. Output
  is redacted (`Redactor`, plus the litmus password) *before* a per-command
  tail cap of 20 KB, printed to the job log and stored in the report.
- **No effect on the result.** `diag_*` is not in the classifier's harness-stage
  list or `PER_HOST_HARNESS_STAGE`, and in acceptance mode only those and the
  `acceptance` stage matter, so any `diag_*` status leaves the state unchanged
  (pinned in `tests/test_multi_host.rb`). A diagnostics exception becomes a
  failed `diag_<host>` stage; an `Interrupt` still propagates and the `ensure`
  still tears everything down.

## 6. What does not change

- **Ledger:** a multi-host target is one entry in
  `acceptance.targets` keyed by `target.name`, exactly like today.
- **Classifier and dashboard:** unchanged; failures classify the same way (`diag_*` stages are evidence only, §5.6).
- **Dual-major (8/9):** the per-profile run loop is unchanged; each profile's
  job provisions its own topology.
- **Docker acceptance:** untouched.
- **`KNOWN_*` generation:** `simp/nfs` becomes eligible for
  `KNOWN_COMPATIBLE.md` only once its acceptance runs green, per the existing gate.

## 7. Risks and open questions

| # | Risk / question | Evidence level | Resolution |
|---|---|---|---|
| R1 | VMs cannot reach each other (isolated networks / no east-west firewall rule) | **Resolved — measured (§4.5)**: shared VPC, internal IPs reachable on NFS ports | none |
| R2 | `ip` returned is external; peers need internal addresses | **Resolved — measured (§4.5)**: `uri` is external and blocks NFS ports; peers must use the internal IP from the metadata server | `configure_peers` reads it over SSH |
| R3 | Service cannot batch VMs in one request | **Resolved — measured (§4.5)**: batch returns one VM twice | Sequential `provision` ×N with `uuid` dedupe |
| R4 | `BEAKER_provision=no` has side effects in beaker-rspec beyond skipping `install_puppet` | Source-read, unverified | Phase 3 live run |
| R5 | The `default`-suite specs lock out the runner's SSH (they manage firewall/SSH via SIMP modules) | Plausible; spec comments show upstream already handles it | Phase 3 |
| R6 | Runtime exceeds job timeout / TTL (3 VMs, several reboots) | Unknown | Measure in Phase 3 |
| R7 | `master` role expects a Puppet Server | Unknown; SIMP specs mostly `apply_manifest` | Check in Phase 3; `install_puppetserver` already exists as an option |
| R8 | `simp-beaker-helpers` gem/bundle-group handling for `:system_tests` | `vm-based-acceptance-testing.md` §7.6 says no handling needed after all | Confirm in Phase 3 |
| R9 | Teardown leaks VMs on partial provisioning failure | Design-covered (§5.5) | Regression test |

## 8. Testing strategy

- **Unit tests** (`tests/`, following the existing pattern): multi-host
  setfile generation (roles, ips, key paths per host); `hosts`/`image`
  exclusivity and host-name/role validation; `provision_many` partial-failure
  returns every created uuid; an `Interrupt` during provisioning or setup
  still tears down every created VM; dotted `BEAKER_FACTER_*` is written on
  every host; invalid names/roles/rake tasks are rejected before anything is
  provisioned; the nodeset write refuses dangling symlinks and escaping
  directories; `build_matrix` output is byte-identical for every
  existing module (regression guard for "zero behavior change").
- **Schema validation** over the full `config/modules.json` before and after.
- **Live verification** on CI for `simp/nfs` — the only evidence that counts
  for R1-R8, consistent with every prior VM-path capability.

## 9. Phasing

**Nothing here requires merging to `main` first.** The provision service
authorizes by run URL: the repo must be under `puppetlabs/` and the event must
be `pull_request` or the repo owner must be `puppetlabs`
(`vm-based-acceptance-testing.md` §2.1). Precedent: that doc's spikes 2 and 3
ran from throwaway branches/PRs.

- **Phase 0 spike:** a throwaway workflow on this branch triggered by
  `pull_request` (a brand-new workflow file with only `workflow_dispatch`
  cannot be dispatched until it exists on the default branch, so use the PR
  trigger, as spike 3 did). Delete the workflow and PR afterwards.
- **Phase 3 live runs:** dispatch the *existing* runner workflow against the
  branch (`gh workflow run compatibility-runner-puppet8.yml --ref
  multi-host-acceptance`). GitHub runs the branch's copy of the workflow,
  including its composite actions. The run must be on the upstream
  `puppetlabs/` repo, not a fork.

| Phase | Scope | Exit criterion |
|---|---|---|
| **0 — Spike** | **Done 2026-12-18** (§4.5). Throwaway workflow removed from the branch. | R1-R3 answered; GCP multi-host is viable |
| **1 — Plumbing** | Schema, validator, matrix, action inputs, runner options, `provision_many`, `Vm` additions, adapter branch, unit tests | Existing modules' matrix output unchanged; unit tests green |
| **2 — `simp/nfs` entry** | Add via the `add-module` flow with an explicit non-voxpupuli `id`; `default` suite only; `acceptance_rake_task` and `beaker_env` set | Schema validation passes |
| **3 — Live iteration** | Run on CI; fix what breaks (R4-R8). Anything built here must be proven necessary by a failing run; revert what a live test shows did not help | `nfs` default suite green on the VM topology |
| **4 — Docs and close-out** | Update the VM design doc, architecture-flow, acceptance audit; close #13 | Docs merged; issue closed |

Follow-ons enabled but not planned here: `simp/rsync` (#12, 2 hosts — likely
a config-only addition once Phase 3 lands) and the `ds389`/`ldap` suites of
`simp/sssd` (#11).
