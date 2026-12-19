# frozen_string_literal: true

require 'fileutils'

module ModuleTester
  class Adapters
    # Where the multi-host path drops its generated setfile inside the cloned
    # module when an acceptance_rake_task is configured (see write_harness_nodeset).
    HARNESS_NODESET = File.join('spec', 'acceptance', 'nodesets', 'harness-multihost.yml').freeze

    def initialize(stage_runner, docker, vm, provision_service, options)
      @stage = stage_runner
      @docker = docker
      @vm = vm
      @provision_service = provision_service
      @options = options
    end

    def run(module_dir, env, profile, result)
      if @options[:test_mode] == 'acceptance'
        run_acceptance(module_dir, env, result, profile)
        return
      end

      run_unit(module_dir, env, profile, result)
    end

    private

    def run_unit(module_dir, env, profile, result)
      # Prefer the rake/bundle path (over PDK) whenever the swap must govern the
      # actual test runtime:
      #   * uses_vox_vars — OpenVox modules whose Gemfile keys off OPENVOX_GEM_VERSION.
      #   * private source — the Gemfile.puppetcore overlay pins puppet/facter to
      #     the private Puppet Core source. PDK ignores that overlay and re-resolves
      #     against its own vendored FOSS puppet for `--puppet-version`, which would
      #     silently bypass the swap while the version probe still reported success.
      capability = result[:capability]
      prefer_rake = (capability.is_a?(Hash) && capability['uses_vox_vars']) ||
                    profile.fetch('gem_source_mode', '') == 'private'

      if @stage.command_available?('pdk') && !prefer_rake
        validate_stage = @stage.run_stage('validate', ['pdk', 'validate', '--puppet-version', profile.fetch('puppet_major').to_s], module_dir, env)
        result[:stages] << validate_stage
        downgrade_stale_reference_validate_failure(result, validate_stage)
        unit_stage = @stage.run_stage('unit', ['pdk', 'test', 'unit', '--puppet-version', profile.fetch('puppet_major').to_s], module_dir, env)
        result[:stages] << unit_stage
        result[:stages] << StageResult.new(
          name: 'fact_provider',
          status: 'passed',
          command: nil,
          exit_code: 0,
          duration_seconds: 0,
          output: 'fact_provider=unknown puppet_provider=unknown detection_method=skipped puppet_detection_method=skipped reason=pdk_adapter_path'
        )
        downgrade_puppet_server_default_unit_failure(result, unit_stage)
        downgrade_choria_openvox_unit_failure(result, unit_stage)
        return
      end

      return unless File.exist?(File.join(module_dir, 'Rakefile')) && @stage.command_available?('bundle')

      # Apply the same precedence guard pattern used for facter/openfact.
      # When both json and json_pure are present, prefer native json before
      # any rake task discovery runs, then record a probe stage for logs.
      json_enforcement = enforce_json_load_path(module_dir, env, profile)
      result[:stages] << JsonProviderDetector.detect(@stage, module_dir, env, enforcement: json_enforcement)

      tasks, rake_tasks_stage = @stage.rake_tasks(module_dir, env)
      result[:stages] << rake_tasks_stage
      if tasks.include?('validate')
        validate_stage = @stage.run_stage('validate', ['bundle', 'exec', 'rake', 'validate'], module_dir, env)
        result[:stages] << validate_stage
        downgrade_stale_reference_validate_failure(result, validate_stage)
      end

      # Detect fact provider once per module before any unit tests run.
      # This is deterministic: it inspects what `require 'facter'` resolves
      # to in the module's bundle plus parses Gemfile.lock. It does not
      # depend on tests actually calling the Facter API.
      enforcement = enforce_facter_load_path(module_dir, env, profile)
      result[:stages] << FactProviderDetector.detect(@stage, module_dir, env, result, enforcement: enforcement)
      result[:stages] << probe_runtime_versions(module_dir, env, 'unit_runtime_probe')

      if tasks.include?('spec')
        unit_stage = @stage.run_stage('unit', ['bundle', 'exec', 'rake', 'spec'], module_dir, env)
        result[:stages] << unit_stage
        downgrade_puppet_server_default_unit_failure(result, unit_stage)
        downgrade_choria_openvox_unit_failure(result, unit_stage)
      elsif tasks.include?('test')
        unit_stage = @stage.run_stage('unit', ['bundle', 'exec', 'rake', 'test'], module_dir, env)
        result[:stages] << unit_stage
        downgrade_puppet_server_default_unit_failure(result, unit_stage)
        downgrade_choria_openvox_unit_failure(result, unit_stage)
      else
        # No rake spec/test task was discovered. Record an explicit
        # failure stage that surfaces the discovered task list so the
        # root cause is visible in the compatibility report and the
        # rake_tasks log artifact can be downloaded for diagnosis.
        available = tasks.empty? ? '(none discovered)' : tasks.sort.uniq.join(', ')
        message = "No 'spec' or 'test' rake task found for module. " \
                  "Available rake tasks: #{available}. " \
                  "See rake_tasks stage log (.stage-rake_tasks.log) for full `rake -AT` output."
        result[:stages] << StageResult.new(
          name: 'unit',
          status: 'failed',
          command: nil,
          exit_code: -1,
          duration_seconds: 0,
          output: message
        )
      end
    end

    def run_acceptance(module_dir, env, result, profile)
      teardown_uuids = []
      diag_targets = [] # {name:, host:, key_path:} per prepared VM, for failure diagnostics only
      return unless @options[:allow_acceptance]
      return unless File.exist?(File.join(module_dir, 'Rakefile')) && @stage.command_available?('bundle')

      tasks, rake_tasks_stage = @stage.rake_tasks(module_dir, env)
      result[:stages] << rake_tasks_stage
      return unless result[:capability]['has_acceptance']
      # A target-configured acceptance_rake_task (e.g. SIMP's beaker:suites[...])
      # is not necessarily listed as 'beaker'; only then is the gate relaxed.
      rake_task = @options[:acceptance_rake_task].to_s.strip
      return unless tasks.include?('beaker') || !rake_task.empty?

      # Applies to every provisioner, before anything is provisioned or built:
      # rake would parse a leading '-' as an option rather than a task name.
      if rake_task.start_with?('-')
        stage_name = @options.fetch(:provisioner, 'docker') == 'gcp' ? 'provision_vm' : 'build_sut_image'
        result[:stages] << Result.failed_stage(stage_name, "acceptance_rake_task #{rake_task.inspect} must not start with '-' (it would be parsed as a rake option)")
        return
      end

      if @options.fetch(:provisioner, 'docker') == 'gcp'
        # The multi-host path appends each uuid to `teardown_uuids` as soon as
        # its VM exists, so the `ensure` below covers VMs created before an
        # exception (including a non-StandardError such as Interrupt).
        acceptance_env, teardown_uuid = prepare_gcp_acceptance_env(module_dir, env, result, profile, teardown_uuids, diag_targets)
        # Single-VM path yields one uuid (or nil), multi-host the same list.
        teardown_uuids |= Array(teardown_uuid)
      else
        acceptance_env = prepare_docker_acceptance_env(env, result, profile)
      end
      return if acceptance_env.nil?

      # Module-specific Beaker env overrides (config/modules.schema.json's
      # acceptanceTarget.beaker_env) — applies to either provisioner, e.g.
      # BEAKER_FACTER_memory.system.total for a module that would otherwise
      # size an operation off a full-size VM's real memory.
      acceptance_env.merge!(@options.fetch(:beaker_env, {}))

      # Strip all secrets from the env before running untrusted test code.
      Docker.strip_secrets_from_env!(acceptance_env)
      record_acceptance_env_diagnostic(result, acceptance_env)

      pre_cmds = @options.fetch(:pre_acceptance_commands, [])
      pre_cmds.each_with_index do |cmd, idx|
        stage = @stage.run_stage("pre_acceptance_setup_#{idx}", ['bash', '-c', cmd], module_dir, acceptance_env)
        result[:stages] << stage
        return if stage.status != 'passed'
      end

      result[:stages] << probe_runtime_versions(module_dir, acceptance_env, 'acceptance_runtime_probe')
      acceptance_stage = @stage.run_stage('acceptance', ['bundle', 'exec', 'rake', rake_task.empty? ? 'beaker' : rake_task], module_dir, acceptance_env)
      result[:stages] << acceptance_stage
      # Only on failure/timeout, and only here — after run_stage has returned,
      # i.e. after its child was reaped — but before the teardown below.
      collect_failure_diagnostics(result, diag_targets) unless acceptance_stage.status == 'passed'
    ensure
      # Best-effort — a failed teardown is not a compatibility concern (see
      # ProvisionService#teardown and docs/vm-based-acceptance-testing.md §9);
      # the service's own run-status reaper and 3h VM TTL are the real
      # guarantee. Runs on every return path above, including exceptions.
      teardown_uuids.each do |uuid|
        teardown_stage = @provision_service.teardown(uuid)
        result[:stages] << teardown_stage if teardown_stage
      rescue StandardError => e
        # One uuid's failure must not skip the rest; the service's reaper and TTL are the backstop.
        result[:stages] << Result.failed_stage('teardown_vm', "Teardown of #{uuid} raised: #{e.message} — relying on service backstops")
      end
    end

    # Docker path (default provisioner). Returns the prepared acceptance_env,
    # or nil if a stage failed and the caller should stop.
    def prepare_docker_acceptance_env(env, result, profile)
      puppet_core_api_key = ENV.fetch('PUPPET_CORE_API_KEY', '').strip
      docker_mode = @options.fetch(:docker_mode, 'sshd')

      acceptance_env = env.dup
      acceptance_env['BEAKER_HYPERVISOR'] = 'docker'

      if @options[:beaker_setfile] && !puppet_core_api_key.empty?
        # Stage 1: Build a Docker image with Puppet Core pre-installed.
        # The API key is used only during the build and is NOT passed to
        # the acceptance test environment, so untrusted module test code
        # cannot read it.
        image_tag, build_stage = @docker.build_puppet_core_image(
          @options[:beaker_setfile],
          profile.fetch('puppet_major'),
          puppet_core_api_key,
          docker_mode: docker_mode,
          install_puppetserver: @options[:install_puppetserver],
          setup_commands: @options.fetch(:setup_commands, [])
        )
        result[:stages] << build_stage
        return nil if build_stage.status != 'passed'

        # Stage 2: Write a clean setfile that references the pre-built
        # image — no secrets embedded anywhere.
        acceptance_env['BEAKER_SETFILE'] = @docker.write_clean_setfile(@options[:beaker_setfile], image_tag, docker_mode: docker_mode)
        acceptance_env['BEAKER_PUPPET_COLLECTION'] = 'preinstalled'
      elsif @options[:beaker_setfile]
        # No API key — fall back to FOSS puppet from public yum.puppet.com
        acceptance_env['BEAKER_SETFILE'] = File.expand_path(@options[:beaker_setfile])
        acceptance_env['BEAKER_PUPPET_COLLECTION'] = "puppet#{profile.fetch('puppet_major')}"
      else
        acceptance_env['BEAKER_PUPPET_COLLECTION'] = "puppet#{profile.fetch('puppet_major')}"
      end

      acceptance_env
    end

    # GCP VM path (docs/vm-based-acceptance-testing.md §3.1). Returns
    # [acceptance_env_or_nil, uuid_or_nil] — the uuid is returned (for
    # teardown) as soon as a VM exists, even if a later stage in this method
    # fails, so a partially-set-up VM is still torn down.
    def prepare_gcp_acceptance_env(module_dir, env, result, profile, created_uuids = [], diag_targets = [])
      return prepare_gcp_multi_host_env(module_dir, env, result, profile, created_uuids, diag_targets) unless Array(@options[:vm_hosts]).empty?

      puppet_core_api_key = ENV.fetch('PUPPET_CORE_API_KEY', '').strip
      if puppet_core_api_key.empty?
        # No FOSS fallback for the VM path — unlike Docker, the VM path
        # exists specifically to exercise Puppet Core, so provisioning a
        # real (cost-bearing) VM without a key to install it would be pure
        # waste. Fail before provisioning anything.
        result[:stages] << Result.failed_stage('provision_vm', 'PUPPET_CORE_API_KEY is required for provisioner=gcp (no FOSS fallback for the VM path)')
        return [nil, nil]
      end

      image = @options[:vm_image]
      if image.to_s.strip.empty?
        result[:stages] << Result.failed_stage('provision_vm', 'No --vm-image specified for provisioner=gcp')
        return [nil, nil]
      end

      run_url = github_run_url
      if run_url.nil?
        result[:stages] << Result.failed_stage('provision_vm', 'GITHUB_REPOSITORY/GITHUB_RUN_ID are not set — required to construct the run URL the provision service authorizes against')
        return [nil, nil]
      end

      # Looked up before provisioning: an unmapped image raises here, with
      # nothing yet created to leak.
      platform = Vm.platform_for_image(image)

      host, provision_stage = @provision_service.provision(image, run_url: run_url)
      result[:stages] << provision_stage
      return [nil, nil] if host.nil?

      # Recorded the moment the VM exists, so an Interrupt/SignalException in
      # any later step (never returning here) still reaches run_acceptance's teardown.
      record_provisioned_uuid(created_uuids, host)
      uuid = host.uuid

      key_path, prepare_stage = @vm.prepare_vm(host, module_dir)
      result[:stages] << prepare_stage
      return [nil, uuid] if key_path.nil?

      diag_targets << { name: 'vm', host: host, key_path: key_path }
      install_stage = @vm.install_puppet_core_vm(
        host, key_path, platform, profile.fetch('puppet_major'), puppet_core_api_key, module_dir,
        install_puppetserver: @options[:install_puppetserver]
      )
      result[:stages] << install_stage
      return [nil, uuid] if install_stage.status != 'passed'

      # Module-specific root setup on the VM guest (acceptanceTarget.
      # vm_setup_commands) — e.g. pre-setting a sysctl a container can't
      # touch. Runs before fact overrides/setfile so the precondition is in
      # place for everything that follows.
      setup_stage = @vm.run_vm_setup_commands(host, key_path, @options.fetch(:vm_setup_commands, []))
      if setup_stage
        result[:stages] << setup_stage
        return [nil, uuid] if setup_stage.status != 'passed'
      end

      # A dotted BEAKER_FACTER_<fact.path> override (acceptanceTarget.beaker_env)
      # needs a correctly-nested facts.d file written directly — see
      # Vm::FACT_OVERRIDE_FILE for why voxpupuli-acceptance's own env-var
      # mechanism can't do this on its own. No-op (nil) when beaker_env has
      # no dotted fact overrides.
      fact_override_stages = @vm.write_fact_overrides(host, key_path, @options.fetch(:beaker_env, {}))
      if fact_override_stages
        result[:stages].concat(fact_override_stages)
        return [nil, uuid] if fact_override_stages.any? { |stage| stage.status != 'passed' }
      end

      acceptance_env = env.dup
      acceptance_env['BEAKER_HYPERVISOR'] = 'none'
      acceptance_env['BEAKER_SETFILE'] = @vm.write_vm_setfile(host, key_path, platform)
      acceptance_env['BEAKER_PUPPET_COLLECTION'] = 'preinstalled'

      [acceptance_env, uuid]
    end

    # Multi-host GCP path (docs/multi-host-acceptance-design.md §5.3). Returns
    # [acceptance_env_or_nil, uuids] — `uuids` is the caller's array
    # (run_acceptance's teardown list), appended to as soon as each VM exists,
    # so teardown covers every created VM on every exit path: a failed stage,
    # a StandardError, or an Interrupt/SignalException that never returns here.
    # Per-host prep reuses the single-VM Vm methods unchanged (through
    # Vm#for_host, which only adds the host name to stage names), sequentially.
    def prepare_gcp_multi_host_env(module_dir, env, result, profile, uuids = [], diag_targets = [])
      puppet_core_api_key = ENV.fetch('PUPPET_CORE_API_KEY', '').strip
      if puppet_core_api_key.empty?
        result[:stages] << Result.failed_stage('provision_vm', 'PUPPET_CORE_API_KEY is required for provisioner=gcp (no FOSS fallback for the VM path)')
        return [nil, uuids]
      end

      # Validate everything (including every image -> platform mapping) before
      # provisioning anything: a bad config should fail free, not after N
      # cost-bearing VMs exist. The schema checks the same rules, but
      # workflow_dispatch's modules_json override bypasses it.
      specs = @options[:vm_hosts]
      errors = multi_host_config_errors(specs)
      unless errors.empty?
        result[:stages] << Result.failed_stage('provision_vm', "Invalid multi-host configuration: #{errors.join('; ')}")
        return [nil, uuids]
      end
      names = specs.map { |spec| spec['name'] }
      platforms = specs.to_h { |spec| [spec['name'], Vm.platform_for_image(spec['image'])] }

      run_url = github_run_url
      if run_url.nil?
        result[:stages] << Result.failed_stage('provision_vm', 'GITHUB_REPOSITORY/GITHUB_RUN_ID are not set — required to construct the run URL the provision service authorizes against')
        return [nil, uuids]
      end

      begin
        hosts, provision_stages = @provision_service.provision_many(
          specs.map { |spec| spec['image'] }, run_url: run_url, names: names,
          on_provisioned: ->(created) { record_provisioned_uuid(uuids, created) }
        )
        result[:stages].concat(provision_stages)
        hosts.each { |created| record_provisioned_uuid(uuids, created) } # a service that never called back
        if hosts.any? { |created| created.uuid.to_s.strip.empty? }
          result[:stages] << Result.failed_stage('provision_vm', 'A provisioned host has no uuid; it cannot be torn down (relying on the service reaper / 3h TTL)')
          return [nil, uuids]
        end
        return [nil, uuids] if hosts.length != specs.length

        entries = []
        specs.zip(hosts).each do |spec, host|
          name = spec['name']
          vm = @vm.for_host(name)

          key_path, prepare_stage = vm.prepare_vm(host, module_dir)
          result[:stages] << prepare_stage
          return [nil, uuids] if key_path.nil?

          install_stage = vm.install_puppet_core_vm(
            host, key_path, platforms.fetch(name), profile.fetch('puppet_major'), puppet_core_api_key, module_dir,
            install_puppetserver: @options[:install_puppetserver]
          )
          result[:stages] << install_stage
          return [nil, uuids] if install_stage.status != 'passed'

          setup_stage = vm.run_vm_setup_commands(host, key_path, @options.fetch(:vm_setup_commands, []))
          if setup_stage
            result[:stages] << setup_stage
            return [nil, uuids] if setup_stage.status != 'passed'
          end

          # Same ordering as the single-VM path: dotted BEAKER_FACTER_<a.b>
          # overrides are written per host (see Vm::FACT_OVERRIDE_FILE) after
          # setup commands and before peer/setfile configuration.
          fact_override_stages = vm.write_fact_overrides(host, key_path, @options.fetch(:beaker_env, {}))
          if fact_override_stages
            result[:stages].concat(fact_override_stages)
            return [nil, uuids] if fact_override_stages.any? { |stage| stage.status != 'passed' }
          end

          entries << { name: name, roles: spec['roles'], host: host, key_path: key_path }
          diag_targets << { name: name, host: host, key_path: key_path }
        end

        peer_stages, peers_ok, internal_ips = @vm.configure_peers(entries, module_dir)
        result[:stages].concat(peer_stages)
        return [nil, uuids] unless peers_ok

        setfile = @vm.write_multi_host_setfile(entries, platforms, internal_ips: internal_ips)
        unless write_harness_nodeset(module_dir, setfile, result)
          return [nil, uuids]
        end

        acceptance_env = env.dup
        acceptance_env['BEAKER_HYPERVISOR'] = 'none'
        acceptance_env['BEAKER_SETFILE'] = setfile
        acceptance_env['BEAKER_PUPPET_COLLECTION'] = 'preinstalled'
        [acceptance_env, uuids]
      rescue StandardError => e
        result[:stages] << Result.failed_stage('multi_host_setup', "multi-host environment setup raised #{e.class}: #{e.message}")
        [nil, uuids]
      end
    end

    # SIMP-style suites (beaker:suites[suite,nodeset]) pick their own nodeset
    # from spec/acceptance/nodesets/ and ignore BEAKER_SETFILE (design §4.2),
    # so when an acceptance_rake_task is configured the generated setfile is
    # also written there as a NEW file — never over an upstream one. Returns
    # true when there is nothing to do or the copy succeeded.
    def write_harness_nodeset(module_dir, setfile, result)
      return true if @options[:acceptance_rake_task].to_s.strip.empty?

      dest = File.join(module_dir, HARNESS_NODESET)
      # File.exist? is false for a dangling symlink, which a write would follow
      # to a path outside the module — the module is untrusted, so refuse any link.
      if File.symlink?(dest) || File.exist?(dest)
        result[:stages] << Result.failed_stage('write_multi_host_setfile', "#{HARNESS_NODESET} already exists in the module; refusing to overwrite an upstream file")
        return false
      end

      ensure_inside_module!(module_dir, File.dirname(dest))
      FileUtils.mkdir_p(File.dirname(dest))
      # O_EXCL never writes through an existing path (links included); NOFOLLOW
      # is a second guard where the platform has it (absent on Windows).
      flags = File::WRONLY | File::CREAT | File::EXCL
      flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
      File.open(dest, flags, 0o644) do |file|
        file.binmode
        file.write(File.binread(setfile))
      end
      true
    rescue StandardError => e
      result[:stages] << Result.failed_stage('write_multi_host_setfile', "cannot write #{HARNESS_NODESET}: #{e.message}")
      false
    end

    # Raises unless `dir` — or, when it does not exist yet, its nearest existing
    # ancestor — resolves inside the module. Checked BEFORE mkdir_p so a
    # symlinked `spec` (etc.) planted by the module cannot make us create or
    # write directories elsewhere. A symlinked nodesets dir that points
    # inside the module (SIMP-style layouts) is fine.
    def ensure_inside_module!(module_dir, dir)
      root = File.realpath(module_dir)
      existing = dir
      existing = File.dirname(existing) until File.exist?(existing)
      real = File.realpath(existing)
      return if real == root || real.start_with?(File.join(root, ''))

      raise "#{File.dirname(HARNESS_NODESET)} resolves outside the module directory (#{real}); refusing to write there"
    end

    # Read-only, best-effort evidence from every prepared VM after a failed
    # `acceptance` stage (Vm#collect_diagnostics). Each host is isolated: a dead
    # or hung host costs at most its own budget and a raise is recorded as a
    # failed `diag_<host>` stage (which the classifier ignores) — nothing here
    # may stop the next host or run_acceptance's teardown. Interrupt and
    # SignalException still propagate; the caller's `ensure` tears down regardless.
    def collect_failure_diagnostics(result, targets)
      targets.each do |target|
        result[:stages] << @vm.collect_diagnostics(target.fetch(:name), target.fetch(:host), target.fetch(:key_path))
      rescue StandardError => e
        result[:stages] << Result.failed_stage("diag_#{target[:name]}", "Diagnostics for #{target[:name]} raised #{e.class}: #{Redactor.redact_sensitive(e.message)}")
      end
    end

    def record_provisioned_uuid(uuids, host)
      uuid = host.uuid
      uuids << uuid unless uuid.to_s.strip.empty? || uuids.include?(uuid)
    end

    # Every error (not just the first) in the multi-host config, as strings;
    # empty means valid. Runs before anything is provisioned.
    def multi_host_config_errors(specs)
      return ["vm_hosts must be an array, got #{specs.class}"] unless specs.is_a?(Array)

      errors = []
      errors << "at least 2 hosts are required, got #{specs.length}" if specs.length < 2

      specs.each_with_index do |spec, index|
        unless spec.is_a?(Hash)
          errors << "host ##{index + 1} is not an object (#{spec.class})"
          next
        end

        name = spec['name']
        errors << "host ##{index + 1}: invalid name #{name.inspect} (must match #{Vm::HOST_NAME_PATTERN.source})" unless Vm.valid_host_name?(name)

        roles = spec['roles']
        if !roles.is_a?(Array) || roles.empty?
          errors << "host #{name.inspect}: roles must be a non-empty array"
        else
          bad = roles.reject { |role| role.is_a?(String) && Vm::HOST_ROLE_PATTERN.match?(role) }
          errors << "host #{name.inspect}: invalid role(s) #{bad.inspect} (must match #{Vm::HOST_ROLE_PATTERN.source})" unless bad.empty?
        end

        image = spec['image']
        if !image.is_a?(String) || image.strip.empty?
          errors << "host #{name.inspect}: image must be a non-empty string"
        else
          begin
            Vm.platform_for_image(image)
          rescue StandardError => e
            errors << e.message
          end
        end
      end

      names = specs.select { |spec| spec.is_a?(Hash) }.map { |spec| spec['name'] }
      duplicates = names.select { |name| names.count(name) > 1 }.uniq
      errors << "Duplicate host names: #{duplicates.map(&:inspect).join(', ')}" unless duplicates.empty?

      # Beaker needs exactly one default host (the Python validator checks the same).
      default_hosts = specs.count { |spec| spec.is_a?(Hash) && spec['roles'].is_a?(Array) && spec['roles'].include?('default') }
      errors << "exactly one host must have the 'default' role, found #{default_hosts}" unless default_hosts == 1

      # The acceptance_rake_task leading-'-' check lives in run_acceptance (all provisioners).
      errors
    end

    def record_acceptance_env_diagnostic(result, acceptance_env)
      diag_lines = []
      diag_lines << "BEAKER_SETFILE=#{acceptance_env['BEAKER_SETFILE']}" if acceptance_env['BEAKER_SETFILE']
      diag_lines << "BEAKER_PUPPET_COLLECTION=#{acceptance_env['BEAKER_PUPPET_COLLECTION']}" if acceptance_env['BEAKER_PUPPET_COLLECTION']
      diag_lines << "BEAKER_HYPERVISOR=#{acceptance_env['BEAKER_HYPERVISOR']}"
      @options.fetch(:beaker_env, {}).each_key { |k| diag_lines << "#{k}=#{acceptance_env[k]} (from acceptanceTarget.beaker_env)" }
      setfile_path = acceptance_env['BEAKER_SETFILE']
      if setfile_path && File.exist?(setfile_path)
        diag_lines << "--- Effective setfile content ---"
        diag_lines << File.read(setfile_path)
      end
      result[:stages] << StageResult.new(
        name: 'acceptance_env',
        status: 'passed',
        command: nil,
        exit_code: 0,
        duration_seconds: 0,
        output: diag_lines.join("\n")
      )
    end

    def github_run_url
      repo = ENV.fetch('GITHUB_REPOSITORY', '').strip
      run_id = ENV.fetch('GITHUB_RUN_ID', '').strip
      return nil if repo.empty? || run_id.empty?

      "https://api.github.com/repos/#{repo}/actions/runs/#{run_id}"
    end

    def probe_runtime_versions(module_dir, env, stage_name)
      script = <<~'RUBY'
        puppet = Gem::Specification.find_all_by_name('puppet').max_by(&:version)
        abort('puppet gem not installed') unless puppet
        expected = ENV.fetch('PUPPET_GEM_VERSION')
        abort("puppet #{puppet.version} != #{expected}") unless puppet.version.to_s == expected
        facter = Gem::Specification.find_all_by_name('facter').max_by(&:version)
        puts "runtime puppet=#{puppet.version} expected=#{expected} facter=#{facter&.version || 'not-installed'}"
      RUBY

      @stage.run_stage(
        stage_name,
        ['bundle', 'exec', 'ruby', '-e', script],
        module_dir,
        env
      )
    end

    def downgrade_puppet_server_default_unit_failure(result, unit_stage)
      return if unit_stage.nil?
      return if unit_stage.status == 'passed'

      output = unit_stage.output.to_s

      # Detect the specific Puppet 8.12 breaking change: the default value of the
      # 'server' setting changed from 'puppet' to '' (empty string).
      # Unit specs that hardcode the old default produce exactly this diff pattern.
      # See: https://help.puppet.com/core/current/Content/PuppetCore/PuppetReleaseNotes/release_notes_puppet_x-8-12-0.htm
      return unless output.include?('"server"=>"puppet"') && output.include?('"server"=>""')

      # Only downgrade when this is the sole rspec failure — don't mask unrelated failures.
      return if output.scan(/::error /).count > 1

      warning = 'Unit spec asserts the Puppet "server" setting default is "puppet", but Puppet Core 8.12+ ' \
                'changed this default to "" (empty string). The spec must be updated to reflect the ' \
                'new Puppet 8.12 behaviour. ' \
                'See: https://help.puppet.com/core/current/Content/PuppetCore/PuppetReleaseNotes/release_notes_puppet_x-8-12-0.htm'

      result[:dependency_status] = 'warning'
      result[:dependency_message] = warning
      Annotations.github_annotation('warning', "#{result[:module]} Puppet 8.12 server default", warning)

      result[:stages] << StageResult.new(
        name: 'puppet_server_default_warning',
        status: 'passed',
        command: nil,
        exit_code: 0,
        duration_seconds: 0,
        output: warning
      )

      unit_stage.status = 'passed'
      unit_stage.exit_code = 0
      unit_stage.output = [
        output,
        'Detected Puppet Core 8.12 server setting default change; unit failure downgraded to compatibility warning.'
      ].join("\n")
    end

    def downgrade_choria_openvox_unit_failure(result, unit_stage)
      return if unit_stage.nil?
      return if unit_stage.status == 'passed'

      output = unit_stage.output.to_s
      return unless output.include?('Choria only supports OpenVox')

      # Only downgrade when ALL rspec failures are attributable to the Choria/OpenVox check.
      # Split on ::error markers and verify every error section contains the Choria message.
      error_sections = output.split(/(?=::error )/).reject { |s| s.strip.empty? }
      choria_errors = error_sections.select { |s| s.start_with?('::error') }
      non_choria_errors = choria_errors.reject { |s| s.include?('Choria only supports OpenVox') }
      return if choria_errors.empty? || non_choria_errors.any?

      warning = 'Unit specs for the r10k::mcollective integration class fail because the choria fixture ' \
                'module only supports OpenVox and raises a hard error when run under Puppet Core. ' \
                'The r10k::mcollective class cannot be used with Puppet Core when mcollective/choria ' \
                'integration is enabled. All other puppet-r10k functionality is compatible with ' \
                'Perforce Puppet products. See KNOWN_INCOMPATIBLE.md for details.'

      result[:dependency_status] = 'warning'
      result[:dependency_message] = warning
      Annotations.github_annotation('warning', "#{result[:module]} choria/mcollective integration", warning)

      result[:stages] << StageResult.new(
        name: 'choria_openvox_warning',
        status: 'passed',
        command: nil,
        exit_code: 0,
        duration_seconds: 0,
        output: warning
      )

      unit_stage.status = 'passed'
      unit_stage.exit_code = 0
      unit_stage.output = [
        output,
        'Detected Choria OpenVox-only restriction; mcollective integration test failures downgraded to compatibility warning.'
      ].join("\n")
    end

    def downgrade_stale_reference_validate_failure(result, validate_stage)
      return if validate_stage.nil?
      return if validate_stage.status == 'passed'

      output = validate_stage.output.to_s
      return unless output.include?('REFERENCE.md is outdated')

      warning = 'REFERENCE.md is outdated; to regenerate: bundle exec rake strings:generate:reference'
      result[:documentation_status] = 'warning'
      result[:documentation_message] = warning
      Annotations.github_annotation('warning', "#{result[:module]} documentation", warning)
      result[:stages] << StageResult.new(
        name: 'documentation_warning',
        status: 'passed',
        command: nil,
        exit_code: 0,
        duration_seconds: 0,
        output: warning
      )

      validate_stage.status = 'passed'
      validate_stage.exit_code = 0
      validate_stage.output = [
        output,
        'Detected stale REFERENCE.md documentation drift; recorded as warning for compatibility classification.'
      ].join("\n")
    end

    # Best-effort enforcement: when the resolved bundle contains both facter
    # and openfact gems, prepend the facter gem's lib/ directory to RUBYOPT
    # so that `require 'facter'` resolves to the Perforce Facter gem instead
    # of OpenFact. This is inherited by child processes spawned via
    # `system()` (e.g. rspec via rake spec).
    #
    # Returns an enforcement status string:
    #   'skipped'   — not applicable (no openfact in bundle, or not private source mode)
    #   'attempted' — tried but could not locate facter gem path
    #   'succeeded' — RUBYOPT prepended successfully
    def enforce_facter_load_path(module_dir, env, profile)
      return 'skipped' unless profile.fetch('gem_source_mode', '') == 'private'

      lockfile_path = FactProviderDetector.resolve_lockfile_path(module_dir, env)
      lock_info = FactProviderDetector.parse_gemfile_lock(lockfile_path)

      return 'skipped' unless lock_info[:openfact] && lock_info[:facter]

      facter_lib = find_facter_gem_lib(module_dir, env, lock_info[:facter])
      return 'attempted' unless facter_lib && File.directory?(facter_lib)

      existing_rubyopt = env.fetch('RUBYOPT', '').to_s
      env['RUBYOPT'] = "-I#{facter_lib} #{existing_rubyopt}".strip

      'succeeded'
    end

    # Locate the installed facter gem's lib/ directory within the bundle path.
    def find_facter_gem_lib(module_dir, env, facter_version)
      # Try `bundle show facter` first — most reliable.
      if @stage.command_available?('bundle')
        stage = @stage.run_stage(
          'facter_gem_path',
          ['bundle', 'show', 'facter'],
          module_dir, env
        )
        if stage.exit_code == 0
          gem_root = stage.output.to_s.strip.lines.last&.strip
          if gem_root && !gem_root.empty?
            lib_path = File.join(gem_root, 'lib')
            return lib_path if File.directory?(lib_path)
          end
        end
      end

      # Fallback: scan the bundle path for the gem directory.
      bundle_path = env.fetch('BUNDLE_PATH', File.join(module_dir, 'vendor', 'bundle')).to_s
      pattern = File.join(bundle_path, '**', "facter-#{facter_version}", 'lib')
      Dir.glob(pattern).first
    end

    # Best-effort enforcement: when both json and json_pure are present,
    # prepend native json's lib dir and preload json via RUBYOPT so later
    # requires resolve to the native gem instead of json_pure.
    #
    # Returns an enforcement status string:
    #   'skipped'   — not applicable (no json_pure in bundle, or not private source mode)
    #   'attempted' — tried but could not locate native json gem path
    #   'succeeded' — RUBYOPT updated successfully
    def enforce_json_load_path(module_dir, env, profile)
      return 'skipped' unless profile.fetch('gem_source_mode', '') == 'private'

      lockfile_path = FactProviderDetector.resolve_lockfile_path(module_dir, env)
      lock_info = JsonProviderDetector.parse_gemfile_lock(lockfile_path)
      return 'skipped' unless lock_info[:json_pure] && lock_info[:json]

      json_lib = find_json_gem_lib(module_dir, env)
      return 'attempted' unless json_lib && File.directory?(json_lib)

      existing_rubyopt = env.fetch('RUBYOPT', '').to_s
      rubyopt = "-I#{json_lib} #{existing_rubyopt}".strip
      rubyopt = "-rjson #{rubyopt}" unless rubyopt.include?('-rjson')
      env['RUBYOPT'] = rubyopt.strip

      'succeeded'
    end

    # Locate the installed native json gem's lib/ directory within the bundle path.
    def find_json_gem_lib(module_dir, env)
      if @stage.command_available?('bundle')
        stage = @stage.run_stage(
          'json_gem_path',
          ['bundle', 'show', 'json'],
          module_dir, env
        )
        if stage.exit_code == 0
          gem_root = stage.output.to_s.strip.lines.last&.strip
          if gem_root && !gem_root.empty?
            lib_path = File.join(gem_root, 'lib')
            return lib_path if File.directory?(lib_path)
          end
        end
      end

      bundle_path = env.fetch('BUNDLE_PATH', File.join(module_dir, 'vendor', 'bundle')).to_s
      pattern = File.join(bundle_path, '**', 'json-*', 'lib')
      Dir.glob(pattern).sort.reverse.find { |path| File.directory?(path) }
    end
  end
end
