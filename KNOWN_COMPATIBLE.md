# Known Compatible Modules

> Auto-generated from `status/ledger.json` by `scripts/render_status_dashboard.py`.
> Do not edit by hand — changes will be overwritten on the next run.

This document lists modules that have been fully validated against Puppet Core on at least one tested major version — meaning all available tests have passed for that major.

Each Puppet major has its own column: **✅ &lt;version(s)&gt;** = fully compatible, listing every version of that major ever confirmed compatible (ascending, oldest first); **❌** = tested on that major but not fully compatible; **—** = not yet tested on that major.

All but the last-listed version are historical: each one reflects the last time the harness tested that exact Puppet Core version and it passed, but the harness does not re-test a version once it moves on to a newer pin, so these are point-in-time attestations, not a live guarantee against today's module release. A version is only listed if it was never subsequently shown to fail while it was still the active pin — see [docs/lean-testing-and-status-ledger-design.md](docs/lean-testing-and-status-ledger-design.md) for the exact semantics.

**N/A in a major column context** (shown in [STATUS.md](STATUS.md), not here) means the module has no acceptance tests in its upstream repository; unit tests alone constitute full coverage. Modules with upstream acceptance tests that cannot currently run in the harness (due to Docker/container limitations) do not count as fully compatible on that major — see [docs/available-acceptance-tests.md](docs/available-acceptance-tests.md) for the full audit including blocked modules.

**Distinction from [KNOWN_INCOMPATIBLE.md](KNOWN_INCOMPATIBLE.md):** Modules listed here have passed all tests available to this harness on at least one major. KNOWN_INCOMPATIBLE.md lists modules tested and found to have compatibility failures on the gating major (or every tested major) and removed from the matrix entirely.

**⚠️ next to a module name** marks it deprecated / no longer maintained upstream. It remains compatible, but consider migrating away from it.

## Compatibility Summary

| Module | Puppet 8 | Puppet 9 |
|--------|---|---|
| [overlookinfra-file_transfer-agent](https://github.com/overlookinfra/file_transfer-agent) | ✅ 8.22.4 | ✅ 9.1.5 |
| [puppet-alternatives](https://github.com/voxpupuli/puppet-alternatives) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-archive](https://github.com/voxpupuli/puppet-archive) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-augeas](https://github.com/voxpupuli/puppet-augeas) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-augeasproviders_core](https://github.com/voxpupuli/puppet-augeasproviders_core) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-augeasproviders_pam](https://github.com/voxpupuli/puppet-augeasproviders_pam) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-augeasproviders_shellvar](https://github.com/voxpupuli/puppet-augeasproviders_shellvar) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-augeasproviders_ssh](https://github.com/voxpupuli/puppet-augeasproviders_ssh) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-augeasproviders_sysctl](https://github.com/voxpupuli/puppet-augeasproviders_sysctl) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-autofs](https://github.com/voxpupuli/puppet-autofs) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-boolean](https://github.com/voxpupuli/puppet-boolean) ⚠️ | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ |
| [puppet-ca_cert](https://github.com/voxpupuli/puppet-ca_cert) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-chrony](https://github.com/voxpupuli/puppet-chrony) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-collectd](https://github.com/voxpupuli/puppet-collectd) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.5 |
| [puppet-confluence](https://github.com/voxpupuli/puppet-confluence) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-corosync](https://github.com/voxpupuli/puppet-corosync) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.5 |
| [puppet-cron](https://github.com/voxpupuli/puppet-cron) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-dnsquery](https://github.com/voxpupuli/puppet-dnsquery) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-elastic_stack](https://github.com/voxpupuli/puppet-elastic_stack) | ✅ 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-elasticsearch](https://github.com/voxpupuli/puppet-elasticsearch) | ✅ 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-epel](https://github.com/voxpupuli/puppet-epel) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-extlib](https://github.com/voxpupuli/puppet-extlib) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ |
| [puppet-filemapper](https://github.com/voxpupuli/puppet-filemapper) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-firewalld](https://github.com/voxpupuli/puppet-firewalld) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-format](https://github.com/voxpupuli/puppet-format) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-gitlab](https://github.com/voxpupuli/puppet-gitlab) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.4, 9.1.5 |
| [puppet-gitlab_ci_runner](https://github.com/voxpupuli/puppet-gitlab_ci_runner) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-grafana](https://github.com/voxpupuli/puppet-grafana) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-hdm](https://github.com/voxpupuli/puppet-hdm) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-hiera](https://github.com/voxpupuli/puppet-hiera) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-jira](https://github.com/voxpupuli/puppet-jira) | ✅ 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.3, 9.1.4, 9.1.5 |
| [puppet-keepalived](https://github.com/voxpupuli/puppet-keepalived) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-kibana](https://github.com/jst-cyr/puppet-kibana) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-kmod](https://github.com/voxpupuli/puppet-kmod) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-logrotate](https://github.com/voxpupuli/puppet-logrotate) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-nfs](https://github.com/voxpupuli/puppet-nfs) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-nftables](https://github.com/voxpupuli/puppet-nftables) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-nginx](https://github.com/voxpupuli/puppet-nginx) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-nodejs](https://github.com/voxpupuli/puppet-nodejs) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-nsswitch](https://github.com/voxpupuli/puppet-nsswitch) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-openldap](https://github.com/voxpupuli/puppet-openldap) | ✅ 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.5 |
| [puppet-openssl](https://github.com/voxpupuli/puppet-openssl) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-patching_as_code](https://github.com/jst-cyr/puppet-patching_as_code) | ✅ 8.22.4 | ✅ 9.1.5 |
| [puppet-php](https://github.com/voxpupuli/puppet-php) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-posix_acl](https://github.com/voxpupuli/puppet-posix_acl) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-postfix](https://github.com/voxpupuli/puppet-postfix) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-prometheus](https://github.com/voxpupuli/puppet-prometheus) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-prometheus_reporter](https://github.com/voxpupuli/puppet-prometheus_reporter) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-python](https://github.com/voxpupuli/puppet-python) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-redis](https://github.com/voxpupuli/puppet-redis) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-selinux](https://github.com/voxpupuli/puppet-selinux) | ✅ 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-snmp](https://github.com/voxpupuli/puppet-snmp) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-squid](https://github.com/voxpupuli/puppet-squid) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-sssd](https://github.com/voxpupuli/puppet-sssd) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-swap_file](https://github.com/voxpupuli/puppet-swap_file) | ✅ 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-systemd](https://github.com/voxpupuli/puppet-systemd) | ✅ 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-telegraf](https://github.com/voxpupuli/puppet-telegraf) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-unattended_upgrades](https://github.com/voxpupuli/puppet-unattended_upgrades) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-windows_firewall](https://github.com/voxpupuli/puppet-windows_firewall) | ✅ 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.3, 9.1.4, 9.1.5 |
| [puppet-yum](https://github.com/voxpupuli/puppet-yum) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [puppet-zypprepo](https://github.com/voxpupuli/puppet-zypprepo) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.0.0, 9.1.0, 9.1.3, 9.1.4, 9.1.5 |
| [saz-puppet-limits](https://github.com/saz/puppet-limits) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.5 |
| [saz-puppet-memcached](https://github.com/saz/puppet-memcached) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.5 |
| [saz-puppet-sudo](https://github.com/saz/puppet-sudo) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.5 |
| [saz-puppet-timezone](https://github.com/saz/puppet-timezone) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ✅ 9.1.5 |
| [smoeding-puppet-debconf](https://github.com/smoeding/puppet-debconf) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ |
| [stschulte-puppet-oracle](https://github.com/stschulte/puppet-oracle) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ |
| [suchpuppet-puppet-resolvconf](https://github.com/suchpuppet/puppet-resolvconf) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ |
| [tragiccode-azure_key_vault](https://github.com/TraGicCode/tragiccode-azure_key_vault) | ✅ 8.20.0, 8.21.0, 8.22.0, 8.22.2, 8.22.3, 8.22.4 | ❌ |
