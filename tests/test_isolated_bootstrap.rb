# frozen_string_literal: true

# Run with: ruby tests/test_isolated_bootstrap.rb  (stdlib minitest only, no bundle needed)
#
# Drives Runner#run_module with stubbed collaborators (clone, repo, bootstrap,
# guardrails, adapters) -- no network, no gem, no server. The "real child
# process" test hands the env the runner built to an actual subprocess.
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative '../lib/module_tester'

class IsolatedBootstrapTest < Minitest::Test
  KEY = 'zz-secret-api-key-0123456789'
  CRED_VARS = %w[PUPPET_CORE_API_KEY PASSWORD USERNAME BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM].freeze
  ENV_VARS = (CRED_VARS + %w[PUPPET_SPLIT_SOURCES]).freeze
  LOCAL_URL = 'http://127.0.0.1:45678'
  PRIVATE = { 'name' => '8-latest-maintained', 'puppet_core_version' => '8.22.4',
              'facter_version' => '4.22.0', 'gem_source_mode' => 'private' }.freeze
  PUBLIC = PRIVATE.merge('gem_source_mode' => 'public').freeze

  # Stands in for PrivateGemRepo; records lifecycle calls.
  class FakeRepo
    attr_reader :stop_calls, :url, :events

    def initialize(events, prepare_ok: true)
      @events = events
      @prepare_ok = prepare_ok
      @stop_calls = 0
    end

    def prepare(result)
      name = @prepare_ok ? 'private_gem_server' : 'private_gem_fetch'
      result[:stages] << ModuleTester::StageResult.new(name: name, status: @prepare_ok ? 'passed' : 'failed',
                                                       command: nil, exit_code: @prepare_ok ? 0 : 1,
                                                       duration_seconds: 0, output: 'fake')
      @url = LOCAL_URL if @prepare_ok
      @events << :repo_prepared
      @prepare_ok
    end

    def stop
      @stop_calls += 1
      @events << :repo_stopped if @stop_calls == 1
    end
  end

  class FakeBootstrap
    attr_reader :calls

    def initialize(events, status: 'passed', raises: nil)
      @events = events
      @status = status
      @raises = raises
      @calls = []
    end

    def run(module_dir, env, result, profile, source_url: nil)
      @events << :bootstrap
      @calls << { env: env.dup, source_url: source_url, profile: profile }
      raise @raises if @raises

      result[:stages] << ModuleTester::StageResult.new(name: 'bootstrap', status: @status, command: nil,
                                                       exit_code: @status == 'passed' ? 0 : 1,
                                                       duration_seconds: 0, output: '')
    end
  end

  class FakeGuardrails
    attr_reader :calls

    def initialize(events)
      @events = events
      @calls = []
    end

    def enforce(_module_dir, env, _result, _profile, source_url: nil)
      @events << :guardrails
      @calls << { env: env.dup, source_url: source_url }
    end
  end

  class FakeAdapters
    attr_reader :envs

    def initialize
      @envs = []
    end

    def run(_module_dir, env, _profile, _result)
      @envs << env.dup
    end
  end

  def setup
    @tmp = Dir.mktmpdir('isoboot')
    @saved = ENV_VARS.to_h { |k| [k, ENV.fetch(k, nil)] }
    CRED_VARS.each { |k| ENV.delete(k) }
    ENV.delete('PUPPET_SPLIT_SOURCES')
    ENV['PUPPET_CORE_API_KEY'] = KEY
    @events = []
  end

  def teardown
    @saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    FileUtils.rm_rf(@tmp)
  end

  def runner(*flags)
    r = ModuleTester::Runner.new(['--workspace-dir', @tmp, '--output-dir', File.join(@tmp, 'out'), *flags])
    r.define_singleton_method(:clone_repo) do |_repo, _ref, dest|
      FileUtils.mkdir_p(dest)
      [true, '']
    end
    r
  end

  # Swaps in the fakes and runs one module through the real run_module.
  def run_module(runner, profile, repo: FakeRepo.new(@events), bootstrap: FakeBootstrap.new(@events))
    guardrails = FakeGuardrails.new(@events)
    adapters = FakeAdapters.new
    created = []
    runner.instance_variable_set(:@bootstrap, bootstrap)
    runner.instance_variable_set(:@guardrails, guardrails)
    runner.instance_variable_set(:@adapters, adapters)
    runner.define_singleton_method(:new_private_gem_repo) do |_profile|
      created << repo
      repo
    end

    result = nil
    error = nil
    capture_io do
      result = runner.send(:run_module, { 'repo' => 'https://example.test/org/puppet-foo', 'ref' => 'main' }, profile)
    rescue StandardError => e
      error = e
    end
    { result: result, error: error, repo: repo, created: created, bootstrap: bootstrap,
      guardrails: guardrails, adapters: adapters }
  end

  def stage_names(result)
    result[:stages].map(&:name)
  end

  # ── Option parsing ─────────────────────────────────────────────────────

  def test_flag_defaults_off_and_parses_on
    refute runner.instance_variable_get(:@options)[:isolated_bootstrap]
    assert runner('--isolated-bootstrap').instance_variable_get(:@options)[:isolated_bootstrap]
  end

  def test_defaults_constant_is_not_mutated_by_parsing
    runner('--isolated-bootstrap')
    refute ModuleTester::Runner::DEFAULTS[:isolated_bootstrap]
  end

  # ── build_environment ──────────────────────────────────────────────────

  def test_flag_off_environment_is_exactly_todays
    env = runner.send(:build_environment, PRIVATE)
    assert_equal 'forge-key', env['USERNAME']
    assert_equal KEY, env['PASSWORD']
    assert_equal "forge-key:#{KEY}", env['BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM']
    assert_equal KEY, env['PUPPET_CORE_API_KEY']
    assert_equal '8.22.4', env['PUPPET_GEM_VERSION']
  end

  def test_isolated_environment_has_all_credential_vars_unset
    env = runner('--isolated-bootstrap').send(:build_environment, PRIVATE, isolated: true)
    CRED_VARS.each { |k| assert env.key?(k) && env[k].nil?, "#{k} must be present-but-nil (unset in children)" }
    assert_equal '8.22.4', env['PUPPET_GEM_VERSION']
  end

  def test_isolated_environment_is_unset_even_when_parent_exports_them
    ENV['PASSWORD'] = 'parent-password'
    ENV['USERNAME'] = 'parent-user'
    env = runner.send(:build_environment, PRIVATE, isolated: true)
    assert_nil env['PASSWORD']
    assert_nil env['USERNAME']
  end

  def test_child_process_cannot_see_credentials_in_isolated_env
    ENV['PASSWORD'] = 'parent-password' # inherited by a naive child
    script = "puts #{CRED_VARS.inspect}.select { |k| ENV.key?(k) }.join(',')"

    naive, status = Open3.capture2e(runner.send(:build_environment, PRIVATE), RbConfig.ruby, '-e', script)
    assert status.success?, naive
    assert_equal CRED_VARS.sort, naive.strip.split(',').sort, 'sanity: flag-off env exposes credentials'

    isolated, status = Open3.capture2e(runner.send(:build_environment, PRIVATE, isolated: true), RbConfig.ruby, '-e', script)
    assert status.success?, isolated
    assert_equal '', isolated.strip
  end

  # ── run_module wiring ──────────────────────────────────────────────────

  def test_flag_off_is_todays_path
    out = run_module(runner, PRIVATE)
    assert_nil out[:error]
    assert_empty out[:created], 'no repo may be created with the flag off'
    call = out[:bootstrap].calls.first
    assert_nil call[:source_url]
    assert_equal KEY, call[:env]['PASSWORD']
    assert_equal "forge-key:#{KEY}", call[:env]['BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM']
    assert_nil out[:guardrails].calls.first[:source_url]
    assert_equal %i[bootstrap guardrails], @events
    refute(stage_names(out[:result]).any? { |n| n.start_with?('private_gem') })
  end

  def test_flag_on_bootstrap_is_credential_free_with_local_source
    out = run_module(runner('--isolated-bootstrap'), PRIVATE)
    assert_nil out[:error]
    call = out[:bootstrap].calls.first
    CRED_VARS.each { |k| assert call[:env].key?(k) && call[:env][k].nil?, k }
    assert_equal LOCAL_URL, call[:source_url]
    assert_equal LOCAL_URL, out[:guardrails].calls.first[:source_url]
    assert_equal(CRED_VARS.map { |k| [k, nil] }.to_h, out[:adapters].envs.first.slice(*CRED_VARS))
    # the runner's own ENV still holds the real key for the Docker/VM paths
    assert_equal KEY, ENV['PUPPET_CORE_API_KEY']
  end

  def test_server_is_stopped_right_after_bootstrap_before_guardrails
    out = run_module(runner('--isolated-bootstrap'), PRIVATE)
    assert_equal %i[repo_prepared bootstrap repo_stopped guardrails], @events
    assert_operator out[:repo].stop_calls, :>=, 1
  end

  def test_non_private_profile_is_a_noop_even_with_flag
    out = run_module(runner('--isolated-bootstrap'), PUBLIC)
    assert_nil out[:error]
    assert_empty out[:created]
    call = out[:bootstrap].calls.first
    assert_nil call[:source_url]
    assert_equal KEY, call[:env]['PASSWORD'], 'env is built exactly as without the flag'
  end

  def test_mirror_mode_fails_fast_without_starting_anything
    ENV['PUPPET_SPLIT_SOURCES'] = 'false'
    out = run_module(runner('--isolated-bootstrap'), PRIVATE)
    assert_nil out[:error]
    assert_empty out[:created]
    assert_empty out[:bootstrap].calls
    assert_empty @events
    stage = out[:result][:stages].last
    assert_equal 'private_gem_server', stage.name
    assert_equal 'failed', stage.status
    assert_match(/PUPPET_SPLIT_SOURCES=true/, stage.output)
    assert_equal 'harness_error', out[:result][:compatibility_state]
  end

  def test_mirror_mode_without_flag_is_unaffected
    ENV['PUPPET_SPLIT_SOURCES'] = 'false'
    out = run_module(runner, PRIVATE)
    assert_equal 1, out[:bootstrap].calls.length
    assert_equal KEY, out[:bootstrap].calls.first[:env]['PASSWORD']
  end

  def test_repo_prepare_failure_is_harness_error_and_skips_bootstrap
    out = run_module(runner('--isolated-bootstrap'), PRIVATE, repo: FakeRepo.new(@events, prepare_ok: false))
    assert_empty out[:bootstrap].calls
    assert_equal 'harness_error', out[:result][:compatibility_state]
    assert_operator out[:repo].stop_calls, :>=, 1
  end

  def test_bootstrap_failure_still_stops_server_and_is_harness_error
    out = run_module(runner('--isolated-bootstrap'), PRIVATE, bootstrap: FakeBootstrap.new(@events, status: 'failed'))
    assert_equal 'harness_error', out[:result][:compatibility_state]
    assert_operator out[:repo].stop_calls, :>=, 1
    assert_equal %i[repo_prepared bootstrap repo_stopped], @events
  end

  def test_bootstrap_raising_still_stops_server
    out = run_module(runner('--isolated-bootstrap'), PRIVATE,
                     bootstrap: FakeBootstrap.new(@events, raises: RuntimeError.new('kaboom')))
    assert_equal 'kaboom', out[:error].message
    assert_operator out[:repo].stop_calls, :>=, 1
  end
end

# Bootstrap/Guardrails honor an explicit source URL and otherwise behave as before.
class SourceUrlOverrideTest < Minitest::Test
  class Stage
    attr_reader :calls

    def initialize
      @calls = []
    end

    def command_available?(_name)
      true
    end

    def run_stage(name, command, cwd, env, *_rest, **_kw)
      @calls << { name: name, command: command, env: env }
      ModuleTester::StageResult.new(name: name, status: 'passed', command: command.join(' '), exit_code: 0,
                                    duration_seconds: 0, output: "Fetching source index from #{env['SEEN_URL']}")
    end
  end

  PROFILE = IsolatedBootstrapTest::PRIVATE

  def setup
    @tmp = Dir.mktmpdir('srcurl')
    File.write(File.join(@tmp, 'Gemfile'), "source 'https://rubygems.org'\ngem 'rake'\n")
    @saved = ENV.fetch('PUPPET_CORE_SOURCE_URL', nil)
    ENV['PUPPET_CORE_SOURCE_URL'] = 'https://real-source.example'
  end

  def teardown
    @saved.nil? ? ENV.delete('PUPPET_CORE_SOURCE_URL') : ENV['PUPPET_CORE_SOURCE_URL'] = @saved
    FileUtils.rm_rf(@tmp)
  end

  def overlay
    File.read(File.join(@tmp, 'Gemfile.puppetcore'))
  end

  def test_default_uses_env_source_url
    ModuleTester::Bootstrap.new(Stage.new).run(@tmp, {}, { stages: [] }, PROFILE)
    assert_includes overlay, "source 'https://real-source.example' do"
  end

  def test_source_url_override_wins
    result = { stages: [] }
    ModuleTester::Bootstrap.new(Stage.new).run(@tmp, {}, result, PROFILE, source_url: 'http://127.0.0.1:1234')
    assert_includes overlay, "source 'http://127.0.0.1:1234' do"
    refute_includes overlay, 'real-source.example'
    note = result[:stages].find { |s| s.name == 'bundle_config_source' }
    assert_includes note.output, 'http://127.0.0.1:1234'
  end

  def test_retry_bundle_install_uses_the_same_credential_free_env
    stage = Stage.new
    bootstrap = ModuleTester::Bootstrap.new(stage)
    env = { 'PASSWORD' => nil, 'USERNAME' => nil }
    # Make the first install fail with the recoverable conflict, the retry pass.
    failing = ModuleTester::StageResult.new(name: 'bootstrap', status: 'failed', command: '', exit_code: 1,
                                            duration_seconds: 0,
                                            output: "Could not find compatible versions\nfoo depends on puppet-resource_api")
    File.write(File.join(@tmp, 'Gemfile'), "gem 'puppet-resource_api', '~> 1.0'\n")
    result = { stages: [] }
    bootstrap.send(:attempt_dependency_recovery, @tmp, env, result, failing)

    retry_call = stage.calls.find { |c| c[:name] == 'bootstrap_puppet_core_retry' }
    refute_nil retry_call
    assert_same env, retry_call[:env]
    assert_nil retry_call[:env]['PASSWORD']
  end

  def test_guardrail_expects_the_override_url
    stage = Class.new { def command_available?(_n) = false }.new
    guardrails = ModuleTester::Guardrails.new(stage)
    saved = ENV.to_h.slice('PUPPET_ENFORCE_PRIVATE_SOURCE', 'PUPPET_ENFORCE_EXACT_PUPPET_VERSION', 'PUPPET_ENFORCE_NO_OPENVOX')
    ENV['PUPPET_ENFORCE_PRIVATE_SOURCE'] = 'true'
    ENV['PUPPET_ENFORCE_EXACT_PUPPET_VERSION'] = 'false'
    ENV['PUPPET_ENFORCE_NO_OPENVOX'] = 'false'
    boot = ->(output) { ModuleTester::StageResult.new(name: 'bootstrap', status: 'passed', output: output) }

    ok = { stages: [boot.call('Fetching source index from http://127.0.0.1:1234/')] }
    guardrails.enforce(@tmp, {}, ok, PROFILE, source_url: 'http://127.0.0.1:1234')
    assert_empty(ok[:stages].select { |s| s.name == 'enforce_private_source' })

    # the real URL is no longer what bootstrap used, so default (no override) fails against it
    bad = { stages: [boot.call('Fetching source index from http://127.0.0.1:1234/')] }
    guardrails.enforce(@tmp, {}, bad, PROFILE)
    assert_equal ['enforce_private_source'], bad[:stages].select { |s| s.status == 'failed' }.map(&:name)
  ensure
    %w[PUPPET_ENFORCE_PRIVATE_SOURCE PUPPET_ENFORCE_EXACT_PUPPET_VERSION PUPPET_ENFORCE_NO_OPENVOX].each do |k|
      saved.key?(k) ? ENV[k] = saved[k] : ENV.delete(k)
    end
  end
end
