# frozen_string_literal: true

# Run with: ruby tests/test_classifier.rb  (stdlib minitest only, no bundle needed)
require 'minitest/autorun'
require 'tmpdir'
require 'yaml'
require_relative '../lib/module_tester/result'
require_relative '../lib/module_tester/classifier'
require_relative '../lib/module_tester/vm'

class ClassifierAcceptanceTest < Minitest::Test
  FIXTURE = File.expand_path('fixtures/acceptance_beaker_paranoid_load_error.txt', __dir__)

  def stage(name, status, output = '')
    ModuleTester::StageResult.new(name: name, status: status, command: '', exit_code: status == 'passed' ? 0 : 1,
                                  duration_seconds: 0, output: output)
  end

  def classify(acceptance_output, status: 'failed')
    result = { auth_status: 'ok', stages: [stage('provision_vm', 'passed'), stage('acceptance', status, acceptance_output)] }
    ModuleTester::Classifier.resolve_state(result, { test_mode: 'acceptance' })
  end

  def beaker_load_error(file: './spec/acceptance/foo_spec.rb', error: 'ArgumentError', top: nil)
    top ||= "# ./.b/ruby/3.2.0/gems/net-ssh-8.3.0/lib/net/ssh.rb:467:in `validate_options!'"
    <<~OUT
      An error occurred while loading #{file}.
      Failure/Error: configure_beaker(modules: :metadata)
      #{error}:
        boom

      #{top}
      # ./.b/ruby/3.2.0/gems/beaker-7.10.0/lib/beaker/ssh_connection.rb:85:in `connect_block'
      # ./.b/ruby/3.2.0/gems/beaker-rspec-9.1.0/lib/beaker-rspec/beaker_shim.rb:45:in `validate'
      # ./.b/ruby/3.2.0/gems/voxpupuli-acceptance-4.4.1/lib/voxpupuli/acceptance/spec_helper_acceptance.rb:17:in `configure_beaker'
      # ./spec/spec_helper_acceptance.rb:8:in `<top (required)>'
      #{file.sub('./', '# ./')}:3:in `<top (required)>'
    OUT
  end

  def test_evidence_fixture_is_harness_error
    assert_equal 'harness_error', classify(File.read(FIXTURE))
  end

  def test_synthetic_beaker_load_error_needs_no_examples_marker
    out = beaker_load_error
    assert_equal 'harness_error', classify("#{out}\nNo examples found.\n")
    assert_equal 'not_compatible', classify(out)
  end

  def test_other_infra_error_classes
    %w[NoMethodError LoadError].each do |klass|
      assert_equal 'harness_error', classify("#{beaker_load_error(error: klass)}\nNo examples found.\n"), klass
    end
  end

  def test_passed_acceptance_stays_compatible
    assert_equal 'compatible', classify(File.read(FIXTURE), status: 'passed')
  end

  def test_module_own_load_error_stays_not_compatible
    out = <<~OUT
      An error occurred while loading ./spec/acceptance/foo_spec.rb.
      Failure/Error: require 'does_not_exist'
      LoadError:
        cannot load such file -- does_not_exist
      # ./spec/acceptance/foo_spec.rb:1:in `<top (required)>'

      No examples found.
    OUT
    assert_equal 'not_compatible', classify(out)
  end

  def test_module_error_in_own_spec_helper_stays_not_compatible
    out = <<~OUT
      An error occurred while loading ./spec/acceptance/foo_spec.rb.
      Failure/Error: configure_beaker(modules: :metadata)
      NoMethodError:
        undefined method `foo' for nil
      # ./spec/spec_helper_acceptance.rb:8:in `<top (required)>'
      # ./spec/acceptance/foo_spec.rb:3:in `<top (required)>'

      No examples found.
    OUT
    assert_equal 'not_compatible', classify(out)
  end

  def test_error_raised_from_module_frame_calling_beaker_stays_not_compatible
    out = beaker_load_error(top: "# ./spec/spec_helper_acceptance.rb:5:in `helper'")
    assert_equal 'not_compatible', classify("#{out}\nNo examples found.\n")
  end

  def test_mixed_infra_and_module_load_errors_stay_not_compatible
    module_err = <<~OUT
      An error occurred while loading ./spec/acceptance/bar_spec.rb.
      Failure/Error: require 'does_not_exist'
      LoadError:
        cannot load such file -- does_not_exist
      # ./spec/acceptance/bar_spec.rb:1:in `<top (required)>'
    OUT
    out = "#{beaker_load_error}\n#{module_err}\nNo examples found.\n"
    assert_equal 'not_compatible', classify(out)
  end

  def test_examples_that_ran_and_failed_stay_not_compatible
    out = <<~OUT
      Failures:

        1) foo works
           Failure/Error: apply_manifest(pp)
           ArgumentError:
             bad thing
           # ./.b/ruby/3.2.0/gems/beaker-7.10.0/lib/beaker/dsl/helpers/puppet_helpers.rb:10:in `apply_manifest'

      3 examples, 1 failure
    OUT
    assert_equal 'not_compatible', classify(out)
  end

  def test_other_error_class_in_beaker_load_stays_not_compatible
    assert_equal 'not_compatible', classify("#{beaker_load_error(error: 'RuntimeError')}\nNo examples found.\n")
  end

  def test_missing_acceptance_stage_is_inconclusive
    result = { auth_status: 'ok', stages: [stage('provision_vm', 'passed')] }
    assert_equal 'inconclusive', ModuleTester::Classifier.resolve_state(result, { test_mode: 'acceptance' })
  end
end

class VmSetfileTest < Minitest::Test
  FakeHost = Struct.new(:ip, :uuid)

  def test_setfile_ssh_hash_has_no_paranoid_key
    Dir.mktmpdir do |dir|
      vm = ModuleTester::Vm.new(nil, dir)
      path = vm.write_vm_setfile(FakeHost.new('203.0.113.10', 'abc'), '/tmp/key', 'el-9-x86_64')
      ssh = YAML.load_file(path).fetch('HOSTS').fetch('gcp-vm').fetch('ssh')
      assert_equal ['/tmp/key'], ssh['keys']
      refute ssh.key?('paranoid')
    end
  end
end

class ClassifierPrivateGemRepoTest < Minitest::Test
  REPO_STAGES = %w[private_gem_fetch private_gem_fetch_facter private_gem_index private_gem_server].freeze

  def stage(name, status)
    ModuleTester::StageResult.new(name: name, status: status, command: '', exit_code: status == 'passed' ? 0 : 1,
                                  duration_seconds: 0, output: '')
  end

  def classify(stages, mode: 'unit')
    ModuleTester::Classifier.resolve_state({ auth_status: 'ok', stages: stages, metadata_status: 'supported' },
                                           { test_mode: mode })
  end

  def test_each_failed_repo_stage_is_a_harness_error_in_both_modes
    REPO_STAGES.each do |name|
      assert_equal 'harness_error', classify([stage(name, 'failed')]), name
      assert_equal 'harness_error', classify([stage(name, 'failed')], mode: 'acceptance'), name
    end
  end

  def test_passed_repo_stages_do_not_affect_the_outcome
    passed = REPO_STAGES.map { |n| stage(n, 'passed') }
    assert_equal 'compatible', classify(passed + [stage('bootstrap', 'passed'), stage('unit', 'passed')])
  end

  def test_similar_but_unlisted_names_are_not_harness_errors
    %w[private_gem private_gem_fetch_puppet gem_fetch private_gem_server_x].each do |name|
      assert_equal 'not_compatible', classify([stage(name, 'failed')]), name
    end
  end

  def test_existing_harness_names_still_match
    %w[clone bootstrap bundle_config_source build_sut_image provision_vm].each do |name|
      assert_equal 'harness_error', classify([stage(name, 'failed')]), name
    end
    assert_equal 'not_compatible', classify([stage('unit', 'failed')])
  end
end

# Per-host fact-override stages (Vm#write_fact_overrides through the host-scoped
# stage decorator) are harness stages like their single-VM counterparts.
class ClassifierPerHostFactOverrideTest < Minitest::Test
  def stage(name, status)
    ModuleTester::StageResult.new(name: name, status: status, command: '', exit_code: status == 'passed' ? 0 : 1,
                                  duration_seconds: 0, output: '')
  end

  def classify(stage_name, status: 'failed')
    ModuleTester::Classifier.resolve_state({ auth_status: 'ok', stages: [stage(stage_name, status), stage('acceptance', 'failed')] },
                                           { test_mode: 'acceptance' })
  end

  def test_failed_per_host_fact_override_stages_are_harness_errors
    %w[read_fact_overrides_nfs-server write_fact_overrides_nfs-client read_fact_overrides_h1 write_fact_overrides_a].each do |name|
      assert_equal 'harness_error', classify(name), name
    end
  end

  def test_unsuffixed_fact_override_stages_are_still_harness_errors
    %w[read_fact_overrides write_fact_overrides].each { |name| assert_equal 'harness_error', classify(name), name }
  end

  def test_passed_per_host_fact_override_stages_do_not_affect_the_result
    assert_equal 'not_compatible', classify('read_fact_overrides_nfs-server', status: 'passed')
  end

  def test_near_miss_fact_override_names_are_not_harness_errors
    ['read_fact_overrides_', 'write_fact_overrides_Upper', 'read_fact_overrides_1host', 'write_fact_overrides_a_b',
     "read_fact_overrides_a\n", 'xread_fact_overrides_a', 'read_fact_overrides_a.b', 'fact_overrides_a'].each do |name|
      assert_equal 'not_compatible', classify(name), name.inspect
    end
  end
end
