# frozen_string_literal: true

# Run with: ruby tests/test_private_gem_repo.rb  (stdlib minitest only, no bundle needed)
#
# Fetch/index stages run against a recording stub StageRunner (no network, no
# gem). The server stage runs a REAL child process (a tiny ruby HTTP
# responder instead of python3, via the server_command seam) so port
# selection, readiness polling and stop/reap are exercised for real.
require 'minitest/autorun'
require 'net/http'
require 'rbconfig'
require 'socket'
require 'tmpdir'
require_relative '../lib/module_tester/result'
require_relative '../lib/module_tester/redactor'
require_relative '../lib/module_tester/stage_runner'
require_relative '../lib/module_tester/docker'
require_relative '../lib/module_tester/private_gem_repo'

class PrivateGemRepoTest < Minitest::Test
  KEY = 'zz-secret-api-key-0123456789'
  SOURCE = 'https://rubygems-puppetcore.puppet.com'
  PROFILE = { 'name' => '8-latest-maintained', 'puppet_core_version' => '8.22.4',
              'facter_version' => '4.22.0', 'gem_source_mode' => 'private' }.freeze
  SECRET_VARS = %w[PUPPET_CORE_API_KEY PASSWORD USERNAME BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM].freeze

  # Records every run_stage call; stages in `fail_on` come back failed.
  class FakeStage
    attr_reader :calls
    attr_accessor :python3

    # `no_download`: fetch stages exit 0 but leave no .gem behind (what a
    # failed `gem fetch` actually does on some RubyGems versions).
    def initialize(fail_on: [], no_download: false)
      @fail_on = fail_on
      @no_download = no_download
      @calls = []
      @python3 = true
    end

    def run_stage(name, command, cwd, env, timeout_seconds = nil, extra_secrets: [], stdin: nil)
      @calls << { name: name, command: command, cwd: cwd, env: env, extra_secrets: extra_secrets }
      failed = @fail_on.include?(name)
      # a successful `gem fetch` leaves <gem>-<version>.gem in its cwd
      FileUtils.touch(File.join(cwd, "#{command[-2]}-#{command[-1]}.gem")) if name.start_with?('private_gem_fetch') && !failed && !@no_download
      ModuleTester::StageResult.new(name: name, status: failed ? 'failed' : 'passed', command: command.join(' '),
                                    exit_code: failed ? 1 : 0, duration_seconds: 0, output: failed ? 'boom' : 'ok')
    end

    def command_available?(_name)
      @python3
    end

    def names
      @calls.map { |c| c[:name] }
    end
  end

  # A real child process: serves the readiness nonce file from the repo dir,
  # answers 200 'ok' to everything else on the given port, and records whether
  # the secret variables were visible to it.
  SERVER_SCRIPT = <<~'RUBY'
    require 'socket'
    port, dir = ARGV
    secrets = %w[PUPPET_CORE_API_KEY PASSWORD USERNAME BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM]
    File.write(File.join(dir, 'env_probe'), secrets.select { |k| ENV.key?(k) }.join(','))
    server = TCPServer.new('127.0.0.1', port.to_i)
    loop do
      c = server.accept
      request = c.gets.to_s
      while (line = c.gets) && line != "\r\n"; end
      body = request.split[1] == '/.harness-nonce' ? File.read(File.join(dir, '.harness-nonce')) : 'ok'
      c.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      c.close
    end
  RUBY

  # A squatter: answers 200 to every request (including the nonce path) with
  # the WRONG body, like a foreign listener that grabbed the port.
  SQUATTER_SCRIPT = <<~'RUBY'
    require 'socket'
    port, _dir = ARGV
    server = TCPServer.new('127.0.0.1', port.to_i)
    loop do
      c = server.accept
      while (line = c.gets) && line != "\r\n"; end
      c.write("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nwrong")
      c.close
    end
  RUBY

  def setup
    @tmp = Dir.mktmpdir('pgr')
    @saved = SECRET_VARS.to_h { |k| [k, ENV.fetch(k, nil)] }
    SECRET_VARS.each { |k| ENV[k] = "inherited-#{k}" }
    ENV['PUPPET_CORE_API_KEY'] = KEY
    @result = { stages: [] }
    @repos = []
  end

  def teardown
    @repos.each(&:stop)
    @saved.each { |k, v| ENV[k] = v }
    FileUtils.rm_rf(@tmp)
  end

  def ruby_server
    ->(port, dir) { [RbConfig.ruby, '-e', SERVER_SCRIPT, port.to_s, dir] }
  end

  def repo(stage, server_command: ruby_server, ready_timeout: 10, profile: PROFILE)
    r = ModuleTester::PrivateGemRepo.new(stage, @tmp, profile, api_key: KEY, source_url: SOURCE,
                                         ready_timeout: ready_timeout, server_command: server_command)
    @repos << r
    r
  end

  def http_code(url, path = '/specs.4.8.gz')
    Net::HTTP.new('127.0.0.1', URI(url).port).get(path).code
  end

  def refused?(url)
    Net::HTTP.new('127.0.0.1', URI(url).port).get('/')
    false
  rescue SystemCallError, IOError
    true
  end

  # ── Fetch / index stages ───────────────────────────────────────────────

  def test_stage_order_and_fetch_commands
    stage = FakeStage.new
    r = repo(stage)
    assert r.prepare(@result)

    assert_equal %w[private_gem_fetch private_gem_fetch_facter private_gem_index], stage.names
    assert_equal %w[private_gem_fetch private_gem_fetch_facter private_gem_index private_gem_server],
                 @result[:stages].map(&:name)
    assert(@result[:stages].all? { |s| s.status == 'passed' })

    puppet_cmd, facter_cmd, index_cmd = stage.calls.map { |c| c[:command] }
    assert_equal [RbConfig.ruby, '-e'], puppet_cmd.first(2)
    assert_includes puppet_cmd[2], 'Gem::GemRunner'
    assert_includes puppet_cmd[2], '"fetch"'
    assert_operator puppet_cmd[2].index('"--clear-sources"'), :<, puppet_cmd[2].index('"--source"')
    assert_equal %w[puppet 8.22.4], puppet_cmd.last(2)
    assert_equal %w[facter 4.22.0], facter_cmd.last(2)
    refute(puppet_cmd.any? { |a| a.include?('://') }, 'no URL of any kind in the exec argv')
    assert_equal %w[gem generate_index -d], index_cmd.first(3)
    assert_equal File.join(@tmp, '.private-gem-repo'), File.expand_path(index_cmd.last)
    assert_equal File.join(@tmp, '.private-gem-repo', 'gems'), File.expand_path(stage.calls[0][:cwd])
  end

  def test_facter_fetch_skipped_without_facter_version
    stage = FakeStage.new
    r = repo(stage, profile: PROFILE.reject { |k, _| k == 'facter_version' })
    assert r.prepare(@result)
    assert_equal %w[private_gem_fetch private_gem_index], stage.names
  end

  def test_key_only_in_fetch_stage_env_and_not_in_the_command_array
    stage = FakeStage.new
    assert repo(stage).prepare(@result)

    fetches = stage.calls.select { |c| c[:name].start_with?('private_gem_fetch') }
    assert_equal 2, fetches.length
    fetches.each do |call|
      assert_includes call[:env]['PRIVATE_GEM_FETCH_SOURCE'], "forge-key:#{KEY}@rubygems-puppetcore.puppet.com"
      assert_equal [KEY], call[:extra_secrets]
      refute call[:command].any? { |a| a.include?(KEY) }, 'key must not be in the command array'
      # inherited secret vars are unset (nil) even for the fetch stage
      SECRET_VARS.each { |k| assert call[:env].key?(k) && call[:env][k].nil?, k }
    end

    others = stage.calls - fetches
    refute_empty others
    others.each do |call|
      refute(call[:env].values.compact.any? { |v| v.to_s.include?(KEY) }, "#{call[:name]} env must not carry the key")
      refute call[:env].key?('PRIVATE_GEM_FETCH_SOURCE')
      SECRET_VARS.each { |k| assert call[:env].key?(k) && call[:env][k].nil?, "#{call[:name]} #{k}" }
    end
  end

  def test_key_is_redacted_from_a_real_fetch_stage_run
    # Real StageRunner + the repo's real fetch_env/extra_secrets wiring; only the
    # command is swapped for a ruby one-liner that tries to leak the key.
    leaker = Class.new(ModuleTester::PrivateGemRepo) do
      private

      def fetch_command(gem, version)
        script = "File.write('#{gem}-#{version}.gem', ''); src = ENV.fetch('PRIVATE_GEM_FETCH_SOURCE'); puts src; puts src[%r{forge-key:([^@]+)@}, 1]; warn src[%r{forge-key:([^@]+)@}, 1]"
        [RbConfig.ruby, '-e', script]
      end
    end
    ENV['PUPPET_CORE_API_KEY'] = 'a-different-key' # so Redactor's own ENV lookup cannot be what hides KEY
    r = leaker.new(ModuleTester::StageRunner.new, @tmp, PROFILE.reject { |k, _| k == 'facter_version' },
                   api_key: KEY, source_url: SOURCE, server_command: ruby_server)
    @repos << r
    stage = nil
    out, = capture_io do
      FileUtils.mkdir_p(File.join(@tmp, '.private-gem-repo', 'gems'))
      stage = r.send(:fetch_gems, @result) && @result[:stages].first
    end

    assert_equal 'passed', stage.status
    refute_includes stage.output, KEY
    refute_includes stage.command, KEY
    refute_includes out, KEY
    assert_includes stage.output, '[REDACTED]'
    log = File.read(File.join(@tmp, '.private-gem-repo', 'gems', '.stage-private_gem_fetch.log'))
    refute_includes log, KEY
  end

  def test_credentialed_url_shape
    r = repo(FakeStage.new)
    assert_equal "https://forge-key:#{KEY}@rubygems-puppetcore.puppet.com", r.send(:credentialed_source_url)

    custom = ModuleTester::PrivateGemRepo.new(FakeStage.new, @tmp, PROFILE, api_key: 'a/b c',
                                              source_url: 'https://example.test:8443/prefix/')
    assert_equal 'https://forge-key:a%2Fb+c@example.test:8443/prefix/', custom.send(:credentialed_source_url)
  end

  def test_failed_fetch_is_reported_and_nothing_else_runs
    stage = FakeStage.new(fail_on: %w[private_gem_fetch])
    started = false
    r = repo(stage, server_command: ->(*) { started = true; [] })
    refute r.prepare(@result)
    assert_equal %w[private_gem_fetch], stage.names
    assert_equal 'failed', @result[:stages].last.status
    refute started
    assert_nil r.url
  end

  def test_platform_variant_of_the_exact_version_is_accepted
    stage = FakeStage.new(no_download: true)
    original = stage.method(:run_stage)
    stage.define_singleton_method(:run_stage) do |name, command, cwd, env, *rest, **kw|
      FileUtils.touch(File.join(cwd, "#{command[-2]}-#{command[-1]}-x86_64-linux.gem")) if name.start_with?('private_gem_fetch')
      original.call(name, command, cwd, env, *rest, **kw)
    end
    assert repo(stage).prepare(@result)
  end

  def test_fetch_that_exits_zero_without_downloading_is_a_failed_stage
    stage = FakeStage.new(no_download: true)
    started = false
    r = repo(stage, server_command: ->(*) { started = true; [] })
    refute r.prepare(@result)
    assert_equal %w[private_gem_fetch], stage.names
    last = @result[:stages].last
    assert_equal 'failed', last.status
    assert_equal 1, last.exit_code
    assert_match(/exited 0 but puppet-8\.22\.4\.gem was not downloaded/, last.output)
    refute started
  end

  def test_failed_facter_fetch_and_failed_index_stop_the_pipeline
    stage = FakeStage.new(fail_on: %w[private_gem_fetch_facter])
    refute repo(stage).prepare(@result)
    assert_equal %w[private_gem_fetch private_gem_fetch_facter], stage.names

    stage = FakeStage.new(fail_on: %w[private_gem_index])
    started = false
    refute repo(stage, server_command: ->(*) { started = true; [] }).prepare({ stages: [] })
    refute started
  end

  # ── Server lifecycle ───────────────────────────────────────────────────

  def test_server_serves_index_then_stop_is_idempotent
    r = repo(FakeStage.new)
    assert r.prepare(@result)

    assert_match(%r{\Ahttp://127\.0\.0\.1:\d+\z}, r.url)
    assert_equal '200', http_code(r.url)
    server_stage = @result[:stages].last
    assert_equal 'private_gem_server', server_stage.name
    assert_equal 'passed', server_stage.status

    url = r.url
    r.stop
    assert refused?(url), 'server must be gone after stop'
    r.stop # idempotent
    r.stop
    assert_nil r.url
  end

  def test_readiness_requires_the_nonce_so_a_port_squatter_is_not_accepted
    squatter = ->(port, dir) { [RbConfig.ruby, '-e', SQUATTER_SCRIPT, port.to_s, dir] }
    r = repo(FakeStage.new, server_command: squatter, ready_timeout: 1)
    refute r.prepare(@result)
    stage = @result[:stages].last
    assert_equal 'private_gem_server', stage.name
    assert_equal 'failed', stage.status
    assert_match(/did not serve the readiness nonce/, stage.output)
    assert_nil r.url
  end

  def test_nonce_file_is_random_per_run_and_served_value_is_what_was_written
    r = repo(FakeStage.new)
    assert r.prepare(@result)
    first = File.read(File.join(@tmp, '.private-gem-repo', '.harness-nonce'))
    assert_match(/\A\h{32}\z/, first)
    assert_equal first, Net::HTTP.new('127.0.0.1', URI(r.url).port).get('/.harness-nonce').body
    r.stop
    r2 = repo(FakeStage.new)
    assert r2.prepare({ stages: [] })
    refute_equal first, File.read(File.join(@tmp, '.private-gem-repo', '.harness-nonce'))
  end

  def test_default_server_command_uses_isolated_python
    cmd = repo(FakeStage.new).send(:default_server_command, 1234, '/x')
    assert_equal %w[python3 -I -m http.server], cmd.first(4)
    assert_includes cmd, '127.0.0.1'
  end

  def test_server_child_env_has_no_secrets
    r = repo(FakeStage.new)
    assert r.prepare(@result)
    probe = File.join(@tmp, '.private-gem-repo', 'env_probe')
    assert_equal '', File.read(probe)
  end

  def test_stop_before_prepare_is_a_noop
    repo(FakeStage.new).stop
  end

  def test_free_port_is_bindable_after_release
    port = ModuleTester::PrivateGemRepo.free_port
    assert_kind_of Integer, port
    assert_operator port, :>, 0
    TCPServer.new('127.0.0.1', port).close
  end

  def test_readiness_timeout_fails_and_kills_the_server
    pid_file = File.join(@tmp, 'pid')
    sleeper = lambda do |_port, _dir|
      [RbConfig.ruby, '-e', "File.write(ARGV[0], Process.pid); sleep 60", pid_file]
    end
    r = repo(FakeStage.new, server_command: sleeper, ready_timeout: 1)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    refute r.prepare(@result)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 20

    stage = @result[:stages].last
    assert_equal 'private_gem_server', stage.name
    assert_equal 'failed', stage.status
    assert_match(/did not serve/, stage.output)
    assert_nil r.url
    assert process_gone?(File.read(pid_file).to_i), 'server process must be killed on failure'
  end

  def test_server_exiting_early_is_a_failed_stage
    r = repo(FakeStage.new, server_command: ->(*) { [RbConfig.ruby, '-e', 'exit 3'] })
    refute r.prepare(@result)
    stage = @result[:stages].last
    assert_equal 'failed', stage.status
    assert_match(/exited before it became ready/, stage.output)
  end

  def test_unspawnable_server_command_is_a_failed_stage
    r = repo(FakeStage.new, server_command: ->(*) { ['definitely-not-a-real-binary-xyz'] })
    refute r.prepare(@result)
    assert_equal 'private_gem_server', @result[:stages].last.name
    assert_equal 'failed', @result[:stages].last.status
  end

  def test_missing_python3_is_a_clear_failed_stage
    stage = FakeStage.new
    stage.python3 = false
    r = ModuleTester::PrivateGemRepo.new(stage, @tmp, PROFILE, api_key: KEY, source_url: SOURCE)
    refute r.prepare(@result)
    last = @result[:stages].last
    assert_equal 'private_gem_server', last.name
    assert_equal 'failed', last.status
    assert_match(/python3 is required/, last.output)
  end

  def process_gone?(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    loop do
      begin
        Process.kill(0, pid)
      rescue Errno::ESRCH, Errno::EINVAL
        return true
      end
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.1
    end
  end
end
