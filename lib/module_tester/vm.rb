# frozen_string_literal: true

require 'fileutils'
require 'yaml'
require 'json'
require 'shellwords'

module ModuleTester
  # VM preparation for the GCP provision-service acceptance path
  # (docs/vm-based-acceptance-testing.md §2.4, §3.1-3.2). A VM returned by
  # ProvisionService arrives reachable only as a non-root "litmus" user with
  # a service-issued password. This class escalates to root via an ephemeral,
  # harness-generated key (so the shared password never reaches the
  # untrusted test stage), installs the Puppet Core agent using the same
  # install logic Docker.puppet_core_agent_install_lines defines, and writes
  # the Beaker setfile that points at the result.
  class Vm
    SSH_OPTS = %w[-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10].freeze

    # Full path, not a bare command — the EL install path (unlike Debian/Ubuntu,
    # see Docker.puppet_core_agent_install_lines) does not symlink facter onto
    # a default PATH, and a non-interactive SSH command does not source
    # /etc/profile.d. Beaker itself always calls out with full paths for the
    # same reason.
    FACTER_BIN = '/opt/puppetlabs/bin/facter'

    # A BEAKER_FACTER_<fact> override (config/modules.schema.json's
    # acceptanceTarget.beaker_env) is consumed by voxpupuli-acceptance's
    # Facts.write_beaker_facts_on, which writes a FLAT, dotted-key external
    # fact file (e.g. {"memory.system.total": "300 MiB"}). Facter's external
    # fact loader takes JSON top-level keys as literal fact names — it does
    # not split on "." — so a dotted key like "memory.system.total" never
    # reaches the nested $facts['memory']['system']['total'] a module
    # actually reads. Confirmed against a live run (puppet-swap_file, Sept
    # 2026): the override was silently a no-op and the module fell back to
    # the VM's real memory. For a genuinely nested fact, the harness has to
    # write the correctly-nested structure itself.
    FACT_OVERRIDE_FILE = '/etc/facter/facts.d/harness-fact-overrides.json'

    # GCP image family -> Beaker platform string (design doc §3.1). Small and
    # mechanical by design — see the doc for why this doesn't need YAML
    # setfiles the way the Docker path does.
    PLATFORM_BY_IMAGE = {
      'rocky-linux-cloud/rocky-linux-9' => 'el-9-x86_64',
      'rhel-9' => 'el-9-x86_64',
      'centos-stream-9' => 'el-9-x86_64',
      'almalinux-cloud/almalinux-9' => 'el-9-x86_64',
      'rocky-linux-cloud/rocky-linux-8' => 'el-8-x86_64',
      'rhel-8' => 'el-8-x86_64',
      'centos-stream-8' => 'el-8-x86_64',
      'rhel-10' => 'el-10-x86_64',
      'debian-13' => 'debian-13-x86_64',
      'ubuntu-2404-lts' => 'ubuntu-24.04-x86_64'
    }.freeze

    # GCE metadata-server endpoint for a VM's INTERNAL address. The provision
    # service only returns the external NAT `uri`, which peers cannot use for
    # anything but SSH (docs/multi-host-acceptance-design.md §4.5).
    METADATA_INTERNAL_IP_URL = 'http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/ip'

    # Marks the /etc/hosts block configure_peers owns, so a rerun replaces it.
    PEERS_BEGIN = '# BEGIN harness-peers'
    PEERS_END = '# END harness-peers'

    # Strict dotted quad: octets 0-255, no leading zeros (ambiguous octal).
    IPV4_OCTET = '(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)'
    IPV4_ADDRESS = /\A#{IPV4_OCTET}(?:\.#{IPV4_OCTET}){3}\z/
    IPV4_LINE = /^\s*(#{IPV4_OCTET}(?:\.#{IPV4_OCTET}){3})\s*$/

    def self.valid_ipv4?(value)
      value.is_a?(String) && IPV4_ADDRESS.match?(value)
    end

    # Multi-host names and roles end up in a root shell script (hostnamectl,
    # the /etc/hosts heredoc), setfile keys and stage-log file names, so they
    # are re-validated here and in Adapters whatever the schema said —
    # workflow_dispatch's modules_json override bypasses the schema. Same
    # patterns as config/modules.schema.json (\A..\z, never ^..$: a newline
    # must not slip through).
    HOST_NAME_PATTERN = /\A[a-z][a-z0-9-]{0,62}\z/
    HOST_ROLE_PATTERN = /\A[A-Za-z0-9_.-]+\z/

    def self.valid_host_name?(name)
      name.is_a?(String) && HOST_NAME_PATTERN.match?(name)
    end

    # Decorates a StageRunner so every stage this Vm runs is named
    # `<stage>_<host>` — multi-host runs reuse prepare_vm / install_puppet_core_vm
    # / run_vm_setup_commands per host, and unsuffixed names would collide in the
    # report and overwrite each other's .stage-*.log files.
    class HostScopedStage
      def initialize(stage_runner, host_name)
        @stage = stage_runner
        @host_name = host_name
      end

      def run_stage(name, *args, **kwargs)
        @stage.run_stage("#{name}_#{@host_name}", *args, **kwargs)
      end
    end

    def initialize(stage_runner, workspace_dir)
      @stage = stage_runner
      @workspace_dir = workspace_dir
    end

    # A Vm whose stage names carry `host_name` (see HostScopedStage). Used by
    # the multi-host path to run the unchanged per-VM methods once per host.
    # The name becomes part of `.stage-<stage>_<name>.log`, so it is re-validated
    # here whatever the caller already checked.
    def for_host(host_name)
      raise ArgumentError, "invalid host name #{host_name.inspect} (must match #{HOST_NAME_PATTERN.source})" unless Vm.valid_host_name?(host_name)

      Vm.new(HostScopedStage.new(@stage, host_name), @workspace_dir)
    end

    def self.platform_for_image(image)
      PLATFORM_BY_IMAGE.fetch(image) { raise "No Beaker platform mapping for GCP image '#{image}' — add one to Vm::PLATFORM_BY_IMAGE" }
    end

    # Escalates from the service's litmus/password login to root via an
    # ephemeral SSH key generated for this run only. Returns
    # [key_path_or_nil, StageResult]. The litmus password is used only in
    # this method (as an ad-hoc `extra_secrets` redaction value, since it is
    # never placed in an env hash — see Redactor) and is discarded once this
    # returns; nothing downstream ever sees it.
    def prepare_vm(host, module_dir)
      key_path = File.expand_path(File.join(@workspace_dir, '.vm-keys', "#{host.uuid}_id_ed25519"))
      FileUtils.mkdir_p(File.dirname(key_path))
      FileUtils.rm_f(key_path)
      FileUtils.rm_f("#{key_path}.pub")

      keygen = @stage.run_stage(
        'prepare_vm_keygen',
        ['ssh-keygen', '-t', 'ed25519', '-N', '', '-f', key_path, '-q'],
        module_dir, {}
      )
      return [nil, keygen] unless keygen.status == 'passed'

      File.chmod(0o600, key_path)
      pubkey = File.read("#{key_path}.pub").strip

      # A freshly-provisioned VM is not immediately reachable — its startup
      # script (creating the litmus user, enabling password auth) needs a
      # few seconds to a couple of minutes to finish. Retry up to 100s before
      # attempting the real escalation, matching the wait loop validated in
      # docs/vm-based-acceptance-testing.md's spike 1/2 workflows (an earlier
      # omission of this loop here caused a real "connection timed out"
      # failure on the first Phase 1 live-verification run).
      wait_script = <<~WAITSCRIPT
        set -uo pipefail
        for i in $(seq 1 20); do
          if sshpass -e ssh #{SSH_OPTS.join(' ')} #{Shellwords.escape("#{host.user}@#{host.ip}")} 'echo ok' 2>/dev/null | grep -q ok; then
            echo "SSH auth succeeded after $((i * 5))s"
            exit 0
          fi
          sleep 5
        done
        echo "Could not authenticate as #{host.user} within 100s" >&2
        exit 1
      WAITSCRIPT

      wait_stage = @stage.run_stage(
        'prepare_vm_wait_ssh',
        ['bash', '-c', wait_script],
        module_dir, { 'SSHPASS' => host.password },
        extra_secrets: [host.password]
      )
      return [nil, wait_stage] unless wait_stage.status == 'passed'

      script = <<~REMOTESCRIPT
        set -euo pipefail
        sudo mkdir -p /root/.ssh
        echo #{Shellwords.escape(pubkey)} | sudo tee -a /root/.ssh/authorized_keys > /dev/null
        sudo chmod 700 /root/.ssh
        sudo chmod 600 /root/.ssh/authorized_keys
        sudo sed -i 's/^#\\?PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
        sudo systemctl restart sshd
      REMOTESCRIPT

      escalate = @stage.run_stage(
        'prepare_vm_escalate',
        ['sshpass', '-e', 'ssh', *SSH_OPTS, "#{host.user}@#{host.ip}", 'bash', '-s'],
        module_dir, { 'SSHPASS' => host.password },
        stdin: script,
        extra_secrets: [host.password]
      )
      return [nil, escalate] unless escalate.status == 'passed'

      verify = @stage.run_stage(
        'prepare_vm_verify_root',
        ['ssh', *SSH_OPTS, '-i', key_path, "root@#{host.ip}", 'whoami'],
        module_dir, {}
      )
      return [nil, verify] unless verify.status == 'passed' && verify.output.to_s.include?('root')

      [key_path, verify]
    end

    # Installs the Puppet Core agent over SSH using the same install logic
    # Docker.puppet_core_agent_install_lines defines for the container path.
    # The API key is interpolated into the script text locally, before it is
    # piped over SSH stdin, so it never appears as a subprocess argv element
    # on either host (verified byte-for-byte in the design doc's spike 1).
    def install_puppet_core_vm(host, key_path, platform, puppet_major, api_key, module_dir, install_puppetserver: false)
      variant, version, = platform.split('-', 3)
      install_lines = Docker.puppet_core_agent_install_lines(
        variant, version, puppet_major,
        api_key_expr: Shellwords.escape(api_key),
        install_puppetserver: install_puppetserver
      )

      script = <<~REMOTESCRIPT
        set -euo pipefail
        #{install_lines.join("\n")}
      REMOTESCRIPT

      @stage.run_stage(
        'install_puppet_core_vm',
        ['ssh', *SSH_OPTS, '-i', key_path, "root@#{host.ip}", 'bash', '-s'],
        module_dir, {},
        stdin: script,
        extra_secrets: [api_key]
      )
    end

    # Runs module-specific root commands on the VM guest itself, after the
    # Puppet Core agent is installed and before Beaker starts (config/
    # modules.schema.json's acceptanceTarget.vm_setup_commands). Exists for
    # preconditions neither pre_acceptance_commands (runs on the GitHub
    # Actions runner, not the VM) nor the module's own manifests can satisfy
    # — e.g. puppet-elasticsearch's `vm.max_map_count` sysctl, a host kernel
    # parameter GCP's default VM image does not set high enough. This is the
    # capability described as "not yet designed" in
    # docs/vm-based-acceptance-testing.md §7.4, and partially prototyped
    # (then fully reverted) for a `setenforce 0` test during the systemd
    # investigation in §7.6 — see that doc for why landing it for real this
    # time comes with explicit result documentation per module. No-op (nil)
    # when there are no commands to run.
    def run_vm_setup_commands(host, key_path, commands)
      return nil if commands.nil? || commands.empty?

      script = <<~REMOTESCRIPT
        set -euo pipefail
        #{commands.join("\n")}
      REMOTESCRIPT

      @stage.run_stage(
        'vm_setup_commands',
        ['ssh', *SSH_OPTS, '-i', key_path, "root@#{host.ip}", 'bash', '-s'],
        @workspace_dir, {},
        stdin: script
      )
    end

    # Fixes the BEAKER_FACTER_<dotted.fact.path> nesting gap described above
    # for FACT_OVERRIDE_FILE. Only dotted (structured) overrides need this —
    # a flat override (e.g. BEAKER_FACTER_role=foo) already works correctly
    # through voxpupuli-acceptance's own mechanism and is left alone, so this
    # returns nil (no stage) when beaker_env has no dotted-fact keys.
    #
    # Reads the real value of each affected top-level fact first and merges
    # the override into it, rather than replacing the fact outright — an
    # external fact's weight (10,000) beats every core resolver for the whole
    # fact, so writing only the overridden leaf would silently blank out
    # every sibling (e.g. memory.swap.*, memory.system.available) a module
    # might also read. Returns an Array of StageResult (1 or 2 entries) so
    # the caller can log/append all of them, or nil if there was nothing to do.
    def write_fact_overrides(host, key_path, beaker_env)
      overrides = parse_nested_fact_overrides(beaker_env)
      return nil if overrides.empty?

      top_names = overrides.keys
      read_stage = @stage.run_stage(
        'read_fact_overrides',
        ['ssh', *SSH_OPTS, '-i', key_path, "root@#{host.ip}", FACTER_BIN, '-j', *top_names],
        @workspace_dir, {}
      )
      return [read_stage] if read_stage.status != 'passed'

      current = begin
        JSON.parse(read_stage.output.to_s)
      rescue JSON::ParserError
        {}
      end

      merged = overrides.each_with_object({}) do |(name, override), acc|
        base = current[name].is_a?(Hash) ? current[name] : {}
        acc[name] = deep_merge_facts(base, override)
      end

      script = <<~REMOTESCRIPT
        set -euo pipefail
        mkdir -p #{File.dirname(FACT_OVERRIDE_FILE)}
        cat > #{FACT_OVERRIDE_FILE} <<'HARNESS_FACT_OVERRIDE_JSON'
        #{JSON.generate(merged)}
        HARNESS_FACT_OVERRIDE_JSON
      REMOTESCRIPT

      write_stage = @stage.run_stage(
        'write_fact_overrides',
        ['ssh', *SSH_OPTS, '-i', key_path, "root@#{host.ip}", 'bash', '-s'],
        @workspace_dir, {},
        stdin: script
      )
      [read_stage, write_stage]
    end

    # Writes a Beaker setfile pointing at the prepared VM. Unlike the Docker
    # path's write_clean_setfile, there is no base setfile to start from —
    # everything Beaker needs (platform, ip, key path) is derived directly
    # (design doc §3.1). No secrets are embedded; the key path is a
    # reference, not key material.
    #
    # roles: ['agent'] mirrors beaker-hostgenerator's own default (every
    # module's own CI setfile gets this for free via that tool;
    # Beaker::Options::Parser#set_default_host! separately auto-adds
    # 'default' to a lone host, but nothing auto-adds 'agent' to a
    # hand-written setfile like this one). Without it, any spec that calls
    # only_host_with_role(hosts, 'agent') — a common Beaker pattern,
    # including puppet-elasticsearch's — fails with "There should be one
    # host with agent defined!" regardless of the module under test.
    def write_vm_setfile(host, key_path, platform)
      setfile = {
        'HOSTS' => {
          'gcp-vm' => {
            'platform' => platform,
            'hypervisor' => 'none',
            'ip' => host.ip,
            'user' => 'root',
            'roles' => ['agent'],
            'ssh' => {
              'keys' => [key_path]
            }
          }
        },
        'CONFIG' => {
          'log_level' => 'verbose',
          'type' => 'foss',
          # Beaker defaults this to 10 (beaker/options/presets.rb) -- the
          # number of trailing lines of a failed command's output embedded
          # in its Beaker::Host::CommandFailure message. For a Puppet apply
          # that fails partway through a large catalog, 10 lines is often
          # just the cascade of downstream "Skipping because of failed
          # dependencies" warnings, with the actual originating resource
          # error pushed out of view above them -- confirmed live on
          # puppet-elasticsearch's first VM run (docs/vm-based-acceptance-
          # testing.md §7.6). Raised well past that cascade's typical size.
          'trace_limit' => 200
        }
      }

      out_dir = File.join(@workspace_dir, '.beaker-setfiles')
      FileUtils.mkdir_p(out_dir)
      out_path = File.join(out_dir, "gcp-#{host.uuid}.yml")
      File.write(out_path, YAML.dump(setfile))
      File.expand_path(out_path)
    end

    # Writes a Beaker setfile for a multi-host topology (docs/multi-host-
    # acceptance-design.md §5.3). Same shape as write_vm_setfile — hypervisor
    # none, root user, per-host key, trace_limit — with one HOSTS entry per
    # host. `hosts_with_keys` is an array of {name:, roles:, host:, key_path:}
    # (host: a ProvisionedHost); `platforms` maps host name -> Beaker platform.
    # `ip` is the EXTERNAL uri: Beaker's SSH keeps using it, while peer traffic
    # goes over the internal addresses configure_peers wrote to /etc/hosts.
    # `internal_ips` (optional, host name -> INTERNAL IPv4, as configure_peers
    # returns it) is written as `vm_ip` on each host that has one: specs that
    # compare `host['vm_ip'] || host['ip']` to the addresses on the host's own
    # interfaces (e.g. simp/nfs's internal_network_info) need the internal
    # address, which the external NAT `ip` never is. Each value came from a
    # remote metadata response, so it must be a strict IPv4 literal (raises
    # ArgumentError otherwise). Omitted when nil/absent, leaving the file as before.
    # Roles are exactly the configured ones (no implicit 'agent', unlike the
    # single-host file): a multi-host module's specs select hosts by the roles
    # its own nodeset defines. No secrets are embedded — the litmus password
    # never leaves prepare_vm, and key_path is a reference, not key material.
    def write_multi_host_setfile(hosts_with_keys, platforms, internal_ips: nil)
      hosts = hosts_with_keys.each_with_object({}) do |entry, acc|
        name = entry.fetch(:name)
        raise ArgumentError, "invalid host name #{name.inspect}" unless Vm.valid_host_name?(name)

        vm_ip = internal_ips && internal_ips[name]
        raise ArgumentError, "invalid internal IPv4 address #{vm_ip.inspect} for host #{name}" if !vm_ip.nil? && !Vm.valid_ipv4?(vm_ip)

        acc[name] = {
          'platform' => platforms.fetch(name),
          'hypervisor' => 'none',
          'ip' => entry.fetch(:host).ip,
          'user' => 'root',
          'roles' => entry.fetch(:roles),
          'ssh' => {
            'keys' => [entry.fetch(:key_path)]
          }
        }
        acc[name]['vm_ip'] = vm_ip unless vm_ip.nil?
      end

      setfile = {
        'HOSTS' => hosts,
        'CONFIG' => {
          'log_level' => 'verbose',
          'type' => 'foss',
          'trace_limit' => 200 # see write_vm_setfile for why this is raised
        }
      }

      out_dir = File.join(@workspace_dir, '.beaker-setfiles')
      FileUtils.mkdir_p(out_dir)
      out_path = File.join(out_dir, "gcp-multi-#{hosts_with_keys.first.fetch(:host).uuid}.yml")
      File.write(out_path, YAML.dump(setfile))
      File.expand_path(out_path)
    end

    # Makes the hosts able to reach each other by name (docs/multi-host-
    # acceptance-design.md §5.4). Reads each VM's INTERNAL address from the
    # GCE metadata server over SSH, then on every host prepends a harness-owned
    # /etc/hosts block mapping every setfile name to its internal address and
    # sets the hostname to the host's own setfile name. Beaker's SSH is
    # unaffected. Returns [stages, ok, addresses]; stops at the first failing
    # stage so the caller can short-circuit (teardown still happens in the
    # caller). `addresses` (host name -> internal IPv4) is only returned on
    # success — failure returns are [stages, false] — and feeds
    # write_multi_host_setfile's `internal_ips:`.
    def configure_peers(hosts_with_keys, module_dir)
      stages = []
      addresses = {}

      # Defense in depth: names are interpolated into a root bash script below.
      bad_name = hosts_with_keys.map { |entry| entry.fetch(:name) }.find { |name| !Vm.valid_host_name?(name) }
      unless bad_name.nil?
        stages << Result.failed_stage('configure_peers', "invalid host name #{bad_name.inspect}; refusing to configure peers")
        return [stages, false]
      end

      hosts_with_keys.each do |entry|
        name = entry.fetch(:name)
        stage = @stage.run_stage(
          "configure_peers_ip_#{name}",
          ['ssh', *SSH_OPTS, '-o', 'LogLevel=ERROR', '-i', entry.fetch(:key_path), "root@#{entry.fetch(:host).ip}",
           "curl -sf --max-time 10 -H 'Metadata-Flavor: Google' #{METADATA_INTERNAL_IP_URL}"],
          module_dir, {}
        )
        stages << stage
        return [stages, false] unless stage.status == 'passed'

        # ssh can print warnings into the same combined stream — take only a line that is just an IPv4 address.
        ip = stage.output.to_s[IPV4_LINE, 1]
        if ip.nil?
          stage.status = 'failed'
          stage.output = "metadata server returned no IPv4 address for #{name}: #{stage.output.to_s[0, 200]}"
          return [stages, false]
        end
        addresses[name] = ip
        stage.output = "#{name} internal ip #{ip}"
      end

      host_lines = addresses.map { |name, ip| "#{ip} #{name}" }
      hosts_with_keys.each do |entry|
        name = entry.fetch(:name)
        # Built from an array (not a squiggly heredoc) so the inner heredoc
        # terminator sits at column 0 whatever the block's length.
        script = [
          'set -euo pipefail',
          "hostnamectl set-hostname #{Shellwords.escape(name)}",
          'tmp=$(mktemp)',
          '{',
          "cat <<'HARNESS_PEERS'",
          PEERS_BEGIN, *host_lines, PEERS_END,
          'HARNESS_PEERS',
          "sed '/#{PEERS_BEGIN}/,/#{PEERS_END}/d' /etc/hosts",
          '} > "$tmp"',
          'cat "$tmp" > /etc/hosts',
          'rm -f "$tmp"',
          ''
        ].join("\n")

        stage = @stage.run_stage(
          "configure_peers_#{name}",
          ['ssh', *SSH_OPTS, '-i', entry.fetch(:key_path), "root@#{entry.fetch(:host).ip}", 'bash', '-s'],
          module_dir, {},
          stdin: script
        )
        stages << stage
        return [stages, false] unless stage.status == 'passed'
      end

      [stages, true, addresses]
    end

    # Failure diagnostics (docs/multi-host-acceptance-design.md §5.6). Called
    # only after the `acceptance` stage failed, to capture what a torn-down VM
    # can no longer tell us (e.g. a `puppet apply` that hung after a reboot).
    # Every command is a hardcoded, read-only constant — nothing here is derived
    # from config or module content — run as `root` over the same per-host key
    # and external address the other stages use. [label, shell command].
    DIAG_COMMANDS = [
      ['uptime', 'uptime'],
      ['systemctl --failed', 'systemctl --failed --no-pager'],
      ['systemctl list-jobs', 'systemctl list-jobs --no-pager'],
      ['ps (newest 60)', 'ps -eo pid,ppid,stat,etime,args --sort=start_time | tail -n 60'],
      ['journalctl warnings', 'journalctl -n 200 --no-pager -p warning'],
      ['journalctl nfs/rpc/firewalld units', 'journalctl -u nfs-server -u nfs-idmapd -u rpcbind -u firewalld -n 100 --no-pager'],
      ['nfs mounts', 'mount | grep nfs'],
      ['exportfs -v', 'exportfs -v'],
      ['firewall-cmd --list-all',
       'if command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --list-all; else echo "firewall-cmd not installed"; fi'],
      ['dmesg (tail 50)', 'dmesg | tail -n 50']
    ].freeze
    DIAG_REMOTE_TIMEOUT = 10  # seconds, enforced on the guest by `timeout`
    DIAG_COMMAND_TIMEOUT = 25 # seconds, hard local limit (ssh connect + remote timeout + slack)
    DIAG_HOST_BUDGET = 60     # seconds of wall clock per host, all commands together
    DIAG_MIN_REMAINING = 5    # do not start a command with less budget than this
    DIAG_OUTPUT_LIMIT = 20_000 # bytes kept per command (the tail)
    DIAG_SSH_OPTS = %w[-o BatchMode=yes -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o LogLevel=ERROR].freeze

    # Returns one StageResult named `diag_<host_name>`: 'passed' once the host
    # answered (individual command exit codes are data, listed in the output),
    # 'failed' when it could not be reached. Never raises for a dead host or a
    # hung command; the output is redacted and capped. Diagnostics are
    # classification-neutral (Classifier only looks at the acceptance stage and
    # an explicit list of harness stages, none of which is `diag_*`).
    def collect_diagnostics(host_name, host, key_path, extra_secrets: [])
      raise ArgumentError, "invalid host name #{host_name.inspect} (must match #{HOST_NAME_PATTERN.source})" unless Vm.valid_host_name?(host_name)

      secrets = [host.password, *extra_secrets]
      started = monotonic_now
      deadline = started + DIAG_HOST_BUDGET
      sections = []
      reachable = true

      DIAG_COMMANDS.each_with_index do |(label, command), index|
        remaining = deadline - monotonic_now
        if remaining < DIAG_MIN_REMAINING
          sections << "=== #{label} ===\n(skipped: #{DIAG_HOST_BUDGET}s per-host diagnostics budget exhausted)"
          next
        end

        argv = ['ssh', *SSH_OPTS, *DIAG_SSH_OPTS, '-i', key_path, "root@#{host.ip}",
                "timeout #{DIAG_REMOTE_TIMEOUT} bash -c #{Shellwords.escape(command)}"]
        out, exit_code, timed_out, elapsed = run_diagnostic_command(argv, [DIAG_COMMAND_TIMEOUT, remaining].min)
        out = Redactor.redact_sensitive(out, secrets) # before the tail cap: a cut must not leave half a secret
        # ssh itself exits 255 on connection failure; if the very first command
        # cannot connect the host is gone — don't burn the budget on the rest.
        if index.zero? && (timed_out || exit_code == 255)
          reachable = false
          sections << "=== #{label} ===\n#{describe_diag_result(out, exit_code, timed_out, elapsed)}"
          break
        end
        sections << "=== #{label} ===\n#{describe_diag_result(out, exit_code, timed_out, elapsed)}"
      rescue StandardError => e
        sections << "=== #{label} ===\n(diagnostic command raised #{e.class}: #{e.message})"
      end

      header = reachable ? "diagnostics for #{host_name} (#{host.ip})" : "host #{host_name} (#{host.ip}) unreachable over ssh; no diagnostics collected"
      text = Redactor.redact_sensitive([header, *sections].join("\n"), secrets)
      puts "\n[diag] #{host_name}\n#{text}"
      StageResult.new(
        name: "diag_#{host_name}", status: reachable ? 'passed' : 'failed',
        command: "read-only diagnostics over ssh (#{DIAG_COMMANDS.length} commands, #{DIAG_HOST_BUDGET}s budget)",
        exit_code: reachable ? 0 : 1, duration_seconds: (monotonic_now - started).round(2), output: text
      )
    end

    # Runs one local command with a hard wall-clock limit: the child is
    # TERMed (then KILLed) at the deadline and always reaped, and only the last
    # DIAG_OUTPUT_LIMIT bytes (x2 before redaction) are kept. Deliberately not
    # StageRunner#run_stage — Open3's block form joins the child without ever
    # killing it, so a hung ssh would outlive its timeout. Public so a test can
    # replace it. Returns [output, exit_code_or_nil, timed_out, seconds].
    def run_diagnostic_command(argv, timeout)
      started = monotonic_now
      deadline = started + timeout
      reader, writer = IO.pipe
      pid = Process.spawn(*argv, in: File::NULL, out: writer, err: writer)
      writer.close
      buffer = String.new(encoding: Encoding::BINARY)
      dropped = 0
      timed_out = false
      status = nil
      begin
        loop do
          remaining = deadline - monotonic_now
          if remaining <= 0 || IO.select([reader], nil, nil, remaining).nil?
            timed_out = true
            break
          end
          begin
            buffer << reader.read_nonblock(8192)
          rescue IO::WaitReadable
            next
          rescue EOFError
            break
          end
          if buffer.bytesize > DIAG_OUTPUT_LIMIT * 2
            dropped += buffer.bytesize - (DIAG_OUTPUT_LIMIT * 2)
            buffer = buffer.byteslice(-DIAG_OUTPUT_LIMIT * 2, DIAG_OUTPUT_LIMIT * 2)
          end
        end
      ensure
        status = reap_diagnostic_child(pid, timed_out || $!)
        reader.close unless reader.closed?
      end
      text = buffer.force_encoding(Encoding::UTF_8).scrub('?')
      text = "[... #{dropped} earlier bytes dropped ...]\n#{text}" if dropped.positive?
      [text, timed_out ? nil : status&.exitstatus, timed_out, (monotonic_now - started).round(2)]
    end

    private

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Waits for `pid`; when `kill` is truthy (deadline hit, or an exception —
    # incl. Interrupt — is propagating) it TERMs first and KILLs after 2s.
    def reap_diagnostic_child(pid, kill)
      if kill
        begin
          Process.kill(Gem.win_platform? ? 'KILL' : 'TERM', pid) # Windows has no TERM
        rescue Errno::ESRCH
          nil
        end
        stop_at = monotonic_now + 2
        while monotonic_now < stop_at
          done = Process.wait2(pid, Process::WNOHANG)
          return done[1] if done

          sleep 0.05
        end
        begin
          Process.kill('KILL', pid)
        rescue Errno::ESRCH
          nil
        end
      end
      Process.wait2(pid)[1]
    rescue Errno::ECHILD
      nil
    end

    # One command's section body: tail-capped, with its exit code or timeout noted.
    def describe_diag_result(output, exit_code, timed_out, elapsed)
      text = output.to_s
      text = "[... truncated to the last #{DIAG_OUTPUT_LIMIT} bytes ...]\n#{text.byteslice(-DIAG_OUTPUT_LIMIT, DIAG_OUTPUT_LIMIT).to_s.scrub('?')}" if text.bytesize > DIAG_OUTPUT_LIMIT
      verdict = timed_out ? "TIMEOUT after #{elapsed}s (killed)" : "exit #{exit_code.inspect}, #{elapsed}s"
      "(#{verdict})\n#{text}".chomp
    end

    # {"BEAKER_FACTER_memory.system.total" => "300 MiB"} ->
    # {"memory" => {"system" => {"total" => "300 MiB"}}}
    def parse_nested_fact_overrides(beaker_env)
      overrides = {}
      beaker_env.each do |key, value|
        match = key.match(/\ABEAKER_FACTER_(.+)\z/)
        next unless match

        segments = match[1].split('.')
        next if segments.length < 2

        top = segments.first
        overrides[top] ||= {}
        deep_set_fact_path!(overrides[top], segments[1..], value)
      end
      overrides
    end

    def deep_set_fact_path!(hash, segments, value)
      if segments.length == 1
        hash[segments.first] = value
      else
        hash[segments.first] ||= {}
        deep_set_fact_path!(hash[segments.first], segments[1..], value)
      end
    end

    def deep_merge_facts(base, override)
      merged = base.is_a?(Hash) ? base.dup : {}
      override.each do |key, value|
        merged[key] = value.is_a?(Hash) ? deep_merge_facts(merged[key], value) : value
      end
      merged
    end
  end
end
