# frozen_string_literal: true

module ModuleTester
  module Classifier
    module_function

    def resolve_state(result, options)
      return 'harness_error' if result[:auth_status] != 'ok'

      harness_stage_failures = result[:stages].any? do |stage|
        next false if stage.status == 'passed'

        %w[
          clone
          bundle_config_path
          bundle_config_multisource
          bundle_config_source
          bootstrap
          bootstrap_dependency_patch
          bootstrap_puppet_core_retry
          private_gem_fetch
          private_gem_fetch_facter
          private_gem_index
          private_gem_server
          build_sut_image
          rake_tasks
          pdk_version
          provision_vm
          prepare_vm_keygen
          prepare_vm_wait_ssh
          prepare_vm_escalate
          prepare_vm_verify_root
          install_puppet_core_vm
          vm_setup_commands
          read_fact_overrides
          write_fact_overrides
          configure_peers
          write_multi_host_setfile
          multi_host_setup
        ].include?(stage.name) || per_host_harness_stage?(stage.name)
      end
      return 'harness_error' if harness_stage_failures

      if options[:test_mode] == 'acceptance'
        acceptance_stage = result[:stages].find { |stage| stage.name == 'acceptance' }
        return 'inconclusive' if acceptance_stage.nil?

        return 'compatible' if acceptance_stage.status == 'passed'
        return 'harness_error' if infra_spec_load_error?(acceptance_stage.output)

        return 'not_compatible'
      end

      failing_stage = result[:stages].any? { |stage| stage.name != 'bootstrap' && stage.status != 'passed' }
      return 'not_compatible' if failing_stage

      metadata_mismatch = result[:metadata_status] != 'supported'
      return 'not_compatible' if metadata_mismatch && options[:metadata_mode] == 'fail'
      return 'conditionally_compatible' if metadata_mismatch
      return 'conditionally_compatible' if result[:dependency_status] == 'warning'
      return 'conditionally_compatible' if result[:documentation_status] == 'warning'
      return 'inconclusive' if result[:stages].empty?

      'compatible'
    end

    # Multi-host runs (docs/multi-host-acceptance-design.md §5.3) reuse the
    # per-VM stages once per host, suffixed `_<host-name>` (a DNS label: no
    # underscores, so the suffix is unambiguous). A failure in any of them is a
    # harness error just like its single-VM counterpart.
    PER_HOST_HARNESS_STAGE = /\A(?:provision_vm|prepare_vm_keygen|prepare_vm_wait_ssh|prepare_vm_escalate|
                              prepare_vm_verify_root|install_puppet_core_vm|vm_setup_commands|
                              read_fact_overrides|write_fact_overrides|
                              configure_peers_ip|configure_peers)_[a-z][a-z0-9-]*\z/x

    def per_host_harness_stage?(name)
      PER_HOST_HARNESS_STAGE.match?(name.to_s)
    end

    ANSI_ESCAPE = /\e\[[0-9;]*m/
    SPEC_LOAD_ERROR_MARKER = 'An error occurred while loading'
    INFRA_ERROR_CLASSES = /^\s*(?:ArgumentError|NoMethodError|LoadError)\b/
    # Topmost backtrace frame must sit inside Beaker/net-ssh gem code, not the module's own files.
    INFRA_GEM_FRAME = %r{\A#\s+\S*/gems/(?:beaker|beaker-rspec|net-ssh)-\d}
    # The failure must have happened while configuring/validating Beaker hosts.
    BEAKER_SETUP_MARKER = /configure_beaker|beaker_shim\.rb:\d+:in [`']validate'/

    # True when an acceptance run died at spec-load time because Beaker/net-ssh
    # itself raised (e.g. a harness setfile option the installed net-ssh rejects),
    # before any example ran. That is an infrastructure fault, not evidence about
    # the module. Deliberately conservative: every spec-load error in the output must
    # match, the run must report "No examples found.", and the raise must originate
    # in Beaker/net-ssh frames during configure_beaker/validate.
    def infra_spec_load_error?(output)
      text = output.to_s.gsub(ANSI_ESCAPE, '')
      return false unless text.include?('No examples found')

      blocks = text.split(SPEC_LOAD_ERROR_MARKER).drop(1)
      return false if blocks.empty?

      blocks.all? { |block| infra_load_error_block?(block) }
    end

    def infra_load_error_block?(block)
      return false unless block.match?(BEAKER_SETUP_MARKER)

      lines = block.lines.map(&:strip)
      failure_idx = lines.index { |line| line.start_with?('Failure/Error:') }
      return false if failure_idx.nil?
      return false unless lines[(failure_idx + 1)..].any? { |line| line.match?(INFRA_ERROR_CLASSES) }

      top_frame = lines.find { |line| line.start_with?('#') }
      !top_frame.nil? && top_frame.match?(INFRA_GEM_FRAME)
    end

    def annotate_metadata_warning(result, metadata_mode)
      return if metadata_mode == 'fail'
      return if result[:metadata_status] == 'supported'

      Annotations.github_annotation('notice', "#{result[:module]} metadata", result[:metadata_message])
    end

    def annotate_result_state(result)
      case result[:compatibility_state]
      when 'compatible'
        Annotations.github_annotation('notice', result[:module], 'Compatibility run clean')
      when 'conditionally_compatible'
        details = []
        details << result[:metadata_message] unless result[:metadata_message].to_s.empty?
        details << result[:dependency_message] unless result[:dependency_message].to_s.empty?
        details << result[:documentation_message] unless result[:documentation_message].to_s.empty?
        message = details.empty? ? 'Compatibility run completed with warnings' : details.join(' | ')
        Annotations.github_annotation('warning', result[:module], message)
      when 'not_compatible'
        Annotations.github_annotation('error', result[:module], 'Compatibility run found failures')
      when 'harness_error'
        Annotations.github_annotation('error', result[:module], 'Harness/bootstrap failure during compatibility run')
      end
    end
  end
end
