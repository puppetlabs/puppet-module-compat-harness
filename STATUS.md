# Module Compatibility Status

> Auto-generated from `status/ledger.json` by `scripts/render_status_dashboard.py`.
> Do not edit by hand — changes will be overwritten on the next run.

**Generated:** 2026-12-23 04:10 UTC  
**Staleness threshold:** 30 days

## Summary

| Metric | Count |
|---|---|
| Active modules | 76 |
| ⚠️ Deprecated (unmaintained upstream) | 1 |
| Retired (incompatible / deprecated) | 1 |

Per-major coverage is tracked independently — a Puppet 9 regression does not affect Puppet 8's numbers or vice versa (docs/puppet-core-9-dual-major-support.md §5).

### Puppet 8

**Puppet Core version(s) seen:** 8.22.4  

| Metric | Count |
|---|---|
| Unit-tested | 76 |
| &nbsp;&nbsp;• unit pass | 76 |
| &nbsp;&nbsp;• unit fail | 0 |
| Acceptance-enabled (running) | 50 |
| &nbsp;&nbsp;• acceptance run | 50 |
| &nbsp;&nbsp;• acceptance pass | 50 |
| &nbsp;&nbsp;• acceptance fail | 0 |
| ⛔ Acceptance blocked (tests exist, can't run here) | 5 |
| 🚧 Acceptance pending (tests exist, not yet wired) | 1 |
| No acceptance tests (N/A) | 20 |
| **Fully compatible** (unit pass + acceptance pass or N/A) | **70** |
| Never tested | 0 |
| Stale | 0 |

### Puppet 9

**Puppet Core version(s) seen:** 9.1.5  

| Metric | Count |
|---|---|
| Unit-tested | 76 |
| &nbsp;&nbsp;• unit pass | 70 |
| &nbsp;&nbsp;• unit fail | 6 |
| Acceptance-enabled (running) | 50 |
| &nbsp;&nbsp;• acceptance run | 50 |
| &nbsp;&nbsp;• acceptance pass | 50 |
| &nbsp;&nbsp;• acceptance fail | 0 |
| ⛔ Acceptance blocked (tests exist, can't run here) | 5 |
| 🚧 Acceptance pending (tests exist, not yet wired) | 1 |
| No acceptance tests (N/A) | 20 |
| **Fully compatible** (unit pass + acceptance pass or N/A) | **64** |
| Never tested | 0 |
| Stale | 0 |

## Active Modules

> Per major: `target:✅/❌` = ran, `N/A` = no acceptance tests exist upstream, `⛔ blocked` = tests exist but cannot run in this harness, `🚧 pending` = tests exist but not yet wired up, `⏳ awaiting run` = enabled but no result yet, `—` = not yet tested on that major. Only ✅/N/A count toward that major's **Fully compatible**.
>
> **Versions** lists every version of that major ever confirmed fully compatible (ascending). Only the last-listed version is live/current — earlier ones are last confirmed as of their own test date and are not re-verified once the harness moves to a newer pin; a version is removed from this list if a later run on that same pin showed it failing.
>
> 🏷️ next to a unit result marks a **known issue** for that major (reason in [Known Issues](#known-issues) below): the module is not re-tested nightly on that major until its upstream, the harness, or the staleness window changes.
>
> ⚠️ next to a module name marks it **deprecated / no longer maintained upstream** — independent of compatibility (a deprecated module can still be fully compatible).

| Module | 8: Unit | 8: Acceptance | 8: Versions | 9: Unit | 9: Acceptance | 9: Versions | Last Tested |
|---|---|---|---|---|---|---|---|
| [overlookinfra-file_transfer-agent](https://github.com/overlookinfra/file_transfer-agent) | ✅ | N/A | 8.22.4 | ✅ | N/A | 9.1.5 | 2026-12-23 |
| [puppet-alternatives](https://github.com/voxpupuli/puppet-alternatives) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-archive](https://github.com/voxpupuli/puppet-archive) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-augeas](https://github.com/voxpupuli/puppet-augeas) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-augeasproviders_core](https://github.com/voxpupuli/puppet-augeasproviders_core) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-augeasproviders_grub](https://github.com/voxpupuli/puppet-augeasproviders_grub) | ✅ | ⛔ blocked | — | ✅ | ⛔ blocked | — | 2026-12-20 |
| [puppet-augeasproviders_pam](https://github.com/voxpupuli/puppet-augeasproviders_pam) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-augeasproviders_shellvar](https://github.com/voxpupuli/puppet-augeasproviders_shellvar) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-augeasproviders_ssh](https://github.com/voxpupuli/puppet-augeasproviders_ssh) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-augeasproviders_sysctl](https://github.com/voxpupuli/puppet-augeasproviders_sysctl) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-autofs](https://github.com/voxpupuli/puppet-autofs) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-boolean](https://github.com/voxpupuli/puppet-boolean) ⚠️ | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ 🏷️ | N/A | — | 2026-12-20 |
| [puppet-ca_cert](https://github.com/voxpupuli/puppet-ca_cert) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-chrony](https://github.com/voxpupuli/puppet-chrony) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-collectd](https://github.com/voxpupuli/puppet-collectd) | ✅ | debian13-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | debian13-systemd:✅ | 9.1.5 | 2026-12-20 |
| [puppet-confluence](https://github.com/voxpupuli/puppet-confluence) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-corosync](https://github.com/voxpupuli/puppet-corosync) | ✅ | ubuntu24-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | ubuntu24-systemd:✅ | 9.1.5 | 2026-12-20 |
| [puppet-cron](https://github.com/voxpupuli/puppet-cron) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-dnsquery](https://github.com/voxpupuli/puppet-dnsquery) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-elastic_stack](https://github.com/voxpupuli/puppet-elastic_stack) | ✅ | el9-gcp:✅ | 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-gcp:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-elasticsearch](https://github.com/voxpupuli/puppet-elasticsearch) | ✅ | el9-gcp:✅ | 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-gcp:✅ | 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-epel](https://github.com/voxpupuli/puppet-epel) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-extlib](https://github.com/voxpupuli/puppet-extlib) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ 🏷️ | N/A | — | 2026-12-20 |
| [puppet-filemapper](https://github.com/voxpupuli/puppet-filemapper) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-firewalld](https://github.com/voxpupuli/puppet-firewalld) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-format](https://github.com/voxpupuli/puppet-format) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-gitlab](https://github.com/voxpupuli/puppet-gitlab) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-gitlab_ci_runner](https://github.com/voxpupuli/puppet-gitlab_ci_runner) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-grafana](https://github.com/voxpupuli/puppet-grafana) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-hdm](https://github.com/voxpupuli/puppet-hdm) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-hiera](https://github.com/voxpupuli/puppet-hiera) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-jira](https://github.com/voxpupuli/puppet-jira) | ✅ | el9-systemd:✅ | 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-keepalived](https://github.com/voxpupuli/puppet-keepalived) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-kibana](https://github.com/jst-cyr/puppet-kibana) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-kmod](https://github.com/voxpupuli/puppet-kmod) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-logrotate](https://github.com/voxpupuli/puppet-logrotate) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-nfs](https://github.com/voxpupuli/puppet-nfs) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-nftables](https://github.com/voxpupuli/puppet-nftables) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-nginx](https://github.com/voxpupuli/puppet-nginx) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-23 |
| [puppet-nodejs](https://github.com/voxpupuli/puppet-nodejs) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-nsswitch](https://github.com/voxpupuli/puppet-nsswitch) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-openldap](https://github.com/voxpupuli/puppet-openldap) | ✅ | debian13-gcp:✅ | 8.22.2, 8.22.3, 8.22.4 | ✅ | debian13-gcp:✅ | 9.1.5 | 2026-12-20 |
| [puppet-openssl](https://github.com/voxpupuli/puppet-openssl) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-patching_as_code](https://github.com/jst-cyr/puppet-patching_as_code) | ✅ | N/A | 8.22.4 | ✅ | N/A | 9.1.5 | 2026-12-20 |
| [puppet-php](https://github.com/voxpupuli/puppet-php) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-posix_acl](https://github.com/voxpupuli/puppet-posix_acl) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-postfix](https://github.com/voxpupuli/puppet-postfix) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-22 |
| [puppet-prometheus](https://github.com/voxpupuli/puppet-prometheus) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-prometheus_reporter](https://github.com/voxpupuli/puppet-prometheus_reporter) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-python](https://github.com/voxpupuli/puppet-python) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-r10k](https://github.com/voxpupuli/puppet-r10k) | ✅ | el9-systemd:✅ | 8.20.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-redis](https://github.com/voxpupuli/puppet-redis) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-23 |
| [puppet-rsyslog](https://github.com/voxpupuli/puppet-rsyslog) | ✅ | ⛔ blocked | — | ✅ | ⛔ blocked | — | 2026-12-20 |
| [puppet-selinux](https://github.com/voxpupuli/puppet-selinux) | ✅ | el9-gcp:✅ | 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-gcp:✅ | 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-snmp](https://github.com/voxpupuli/puppet-snmp) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-23 |
| [puppet-squid](https://github.com/voxpupuli/puppet-squid) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-sssd](https://github.com/voxpupuli/puppet-sssd) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-swap_file](https://github.com/voxpupuli/puppet-swap_file) | ✅ | el9-gcp:✅ | 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-gcp:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-systemd](https://github.com/voxpupuli/puppet-systemd) | ✅ | el9-gcp:✅ | 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-gcp:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-23 |
| [puppet-telegraf](https://github.com/voxpupuli/puppet-telegraf) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-unattended_upgrades](https://github.com/voxpupuli/puppet-unattended_upgrades) | ✅ | ubuntu24-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | ubuntu24-systemd:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-23 |
| [puppet-vault_lookup](https://github.com/voxpupuli/puppet-vault_lookup) | ✅ | ⛔ blocked | — | ✅ | ⛔ blocked | — | 2026-12-20 |
| [puppet-wget](https://github.com/voxpupuli/puppet-wget) | ✅ | ⛔ blocked | — | ✅ | ⛔ blocked | — | 2026-12-20 |
| [puppet-windows_firewall](https://github.com/voxpupuli/puppet-windows_firewall) | ✅ | N/A | 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-windowsfeature](https://github.com/voxpupuli/puppet-windowsfeature) | ✅ | 🚧 pending | — | ✅ | 🚧 pending | — | 2026-12-20 |
| [puppet-yum](https://github.com/voxpupuli/puppet-yum) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [puppet-zypprepo](https://github.com/voxpupuli/puppet-zypprepo) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | N/A | 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 | 2026-12-20 |
| [saz-puppet-limits](https://github.com/saz/puppet-limits) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.1.5 | 2026-12-20 |
| [saz-puppet-memcached](https://github.com/saz/puppet-memcached) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.1.5 | 2026-12-20 |
| [saz-puppet-sudo](https://github.com/saz/puppet-sudo) | ✅ | el9:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9:✅ | 9.1.5 | 2026-12-20 |
| [saz-puppet-timezone](https://github.com/saz/puppet-timezone) | ✅ | el9-systemd:✅ | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ | el9-systemd:✅ | 9.1.5 | 2026-12-20 |
| [smoeding-puppet-debconf](https://github.com/smoeding/puppet-debconf) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ 🏷️ | N/A | — | 2026-12-20 |
| [stschulte-puppet-oracle](https://github.com/stschulte/puppet-oracle) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ 🏷️ | N/A | — | 2026-12-20 |
| [suchpuppet-puppet-resolvconf](https://github.com/suchpuppet/puppet-resolvconf) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ 🏷️ | N/A | — | 2026-12-20 |
| [tragiccode-azure_key_vault](https://github.com/TraGicCode/tragiccode-azure_key_vault) | ✅ | N/A | 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ 🏷️ | N/A | — | 2026-12-20 |
| [treydock-puppet-kdump](https://github.com/treydock/puppet-kdump) | ✅ | ⛔ blocked | — | ✅ | ⛔ blocked | — | 2026-12-20 |

## Known Issues

| Module | Puppet | Since | Reason |
|---|---|---|---|
| puppet-boolean | 9 | 2026-12-18 | Ruby 4: voxpupuli-acceptance ~> 1.0 caps Ruby < 4; metadata declares puppet < 7 |
| puppet-extlib | 9 | 2026-12-18 | spec expects Puppet server setting default 'puppet'; Puppet 9 returns empty string (extlib__puppet_config fact spec) |
| smoeding-puppet-debconf | 9 | 2026-12-18 | Ruby 4: voxpupuli-release ~> 4.0 caps Ruby < 4; no puppet range in metadata |
| stschulte-puppet-oracle | 9 | 2026-12-18 | rspec-puppet-facts ~> 3.0 needs puppet < 9; metadata declares puppet < 9 |
| suchpuppet-puppet-resolvconf | 9 | 2026-12-18 | Ruby 4: github-changelog-generator gemspec uses removed default_executable; metadata declares puppet < 9 |
| tragiccode-azure_key_vault | 9 | 2026-12-18 | puppetlabs_spec_helper ~> 8.0 resolves to puppet-syntax needing puppet < 9; metadata declares puppet < 9 |

> ⛔ **blocked** / 🚧 **pending** modules have acceptance tests upstream that the harness did not run, so their compatibility is confirmed by unit tests only — not fully. The per-module reasons are documented in [docs/available-acceptance-tests.md](docs/available-acceptance-tests.md).

## Retired / Removed

| Module | Disposition | Last Known Unit (8) | Last Tested |
|---|---|---|---|
| [puppet-openvox_bootstrap](https://github.com/voxpupuli/puppet-openvox_bootstrap) | incompatible | ✅ | 2026-07-18 |
