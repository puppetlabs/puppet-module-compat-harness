# frozen_string_literal: true

# Run with: ruby tests/test_isolated_bootstrap_gaps.rb  (stdlib minitest only)
#
# Gap-closing tests added in the test-quality pass. Tests tagged KNOWN DEFECT
# assert the INTENDED behavior and are skipped until the production code is fixed.
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative 'test_private_gem_repo'
require_relative 'test_isolated_bootstrap'

class PrivateGemRepoGapsTest < PrivateGemRepoTest
  # Inherit helpers only; do not re-run the parent's tests here.
  undef_method(*PrivateGemRepoTest.instance_methods(false).grep(/\Atest_/))

  def test_url_escaped_form_of_key_is_redacted_from_output
    special = 'a/b c+d=key'
    leaker = Class.new(ModuleTester::PrivateGemRepo) do
      private

      def fetch_command(gem, version)
        script = "File.write('#{gem}-#{version}.gem', ''); puts ENV.fetch('PRIVATE_GEM_FETCH_SOURCE')"
        [RbConfig.ruby, '-e', script]
      end
    end
    r = leaker.new(ModuleTester::StageRunner.new, @tmp, PROFILE.reject { |k, _| k == 'facter_version' },
                   api_key: special, source_url: SOURCE)
    @repos << r
    FileUtils.mkdir_p(File.join(@tmp, '.private-gem-repo', 'gems'))
    capture_io { r.send(:fetch_gems, @result) }
    out = @result[:stages].first.output
    refute_includes out, CGI.escape(special)
    refute_includes out, special
  end

  def test_prepare_raising_after_spawn_is_cleaned_up_by_stop
    pid_file = File.join(@tmp, 'pid')
    sleeper = ->(_p, _d) { [RbConfig.ruby, '-e', 'File.write(ARGV[0], Process.pid); sleep 60', pid_file] }
    r = repo(FakeStage.new, server_command: sleeper)
    r.define_singleton_method(:wait_until_ready) { |_url| raise 'boom after spawn' }
    assert_raises(RuntimeError) { r.prepare(@result) }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.1 until File.exist?(pid_file) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    r.stop # what Runner's outer ensure does
    assert process_gone?(File.read(pid_file).to_i), 'stop must reap a server left by a raising prepare'
  end

  def test_fetch_must_not_accept_a_longer_version_gem_file
    stage = FakeStage.new(no_download: true)
    original = stage.method(:run_stage)
    stage.define_singleton_method(:run_stage) do |name, command, cwd, env, *rest, **kw|
      if name.start_with?('private_gem_fetch')
        FileUtils.touch(File.join(cwd, "#{command[-2]}-#{command[-1]}0.gem")) # 8.22.40 / 4.22.00
      end
      original.call(name, command, cwd, env, *rest, **kw)
    end
    refute repo(stage).prepare(@result)
  end

  # Runs the REAL fetch_command in a real child ruby, with RUBYLIB pointing at a
  # stub rubygems/gem_runner.rb that records what the process looked like and
  # what RubyGems was handed (so no network and no real `gem`).
  def run_real_fetch_command(stub_body)
    lib = File.join(@tmp, 'stublib', 'rubygems')
    FileUtils.mkdir_p(lib)
    File.write(File.join(lib, 'gem_runner.rb'), stub_body)
    r = repo(FakeStage.new)
    cmd = r.send(:fetch_command, 'puppet', '8.22.4')
    env = { 'RUBYLIB' => File.join(@tmp, 'stublib'), 'PRIVATE_GEM_FETCH_SOURCE' => r.send(:credentialed_source_url) }
    out, status = Open3.capture2e(env, *cmd, chdir: @tmp)
    [cmd, out, status]
  end

  def test_gem_process_argv_never_contains_the_key
    stub = <<~'RUBY'
      module Gem
        class GemRunner
          def run(args)
            File.write('recorded_args', args.join("\n"))
            File.write('recorded_cmdline', File.binread('/proc/self/cmdline')) if File.exist?('/proc/self/cmdline')
          end
        end
      end
    RUBY
    cmd, out, status = run_real_fetch_command(stub)
    assert status.success?, out
    refute(cmd.any? { |a| a.include?(KEY) }, 'key must not be in the exec argv')
    # RubyGems itself DID receive the credentialed source, in-process
    args = File.read(File.join(@tmp, 'recorded_args')).split("\n")
    assert_equal %w[fetch puppet -v 8.22.4 --clear-sources --source], args.first(6)
    assert_includes args.last, "forge-key:#{KEY}@"
    cmdline = File.join(@tmp, 'recorded_cmdline')
    refute_includes File.binread(cmdline), KEY if File.exist?(cmdline) # real /proc/<pid>/cmdline of the fetch process
  end

  def test_fetch_command_propagates_rubygems_exit_status
    stub = <<~'RUBY'
      module Gem
        class GemRunner
          def run(_args)
            exit 7
          end
        end
      end
    RUBY
    _cmd, _out, status = run_real_fetch_command(stub)
    assert_equal 7, status.exitstatus
  end

end

class IsolatedBootstrapGapsTest < IsolatedBootstrapTest
  undef_method(*IsolatedBootstrapTest.instance_methods(false).grep(/\Atest_/))

  class RaisingRepo < IsolatedBootstrapTest::FakeRepo
    def prepare(_result)
      @events << :repo_prepared
      raise 'spawned then blew up'
    end
  end

  def test_prepare_raising_still_stops_the_repo
    out = run_module(runner('--isolated-bootstrap'), PRIVATE, repo: RaisingRepo.new(@events))
    assert_equal 'spawned then blew up', out[:error].message
    assert_operator out[:repo].stop_calls, :>=, 1
    assert_empty out[:bootstrap].calls
  end

  def test_flag_off_bootstrap_message_is_unchanged
    ENV['PUPPET_CORE_SOURCE_URL'] = 'https://real-source.example'
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'Gemfile'), "gem 'rake'\n")
      result = { stages: [] }
      stage = SourceUrlOverrideTest::Stage.new
      ModuleTester::Bootstrap.new(stage).run(dir, {}, result, PRIVATE)
      note = result[:stages].find { |s| s.name == 'bundle_config_source' }
      assert_equal 'Using authenticated source: https://real-source.example', note.output
    end
  ensure
    ENV.delete('PUPPET_CORE_SOURCE_URL')
  end

  def test_empty_source_url_override_falls_back_to_env
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'Gemfile'), "gem 'rake'\n")
      ENV['PUPPET_CORE_SOURCE_URL'] = 'https://real-source.example'
      ModuleTester::Bootstrap.new(SourceUrlOverrideTest::Stage.new).run(dir, {}, { stages: [] }, PRIVATE, source_url: '')
      assert_includes File.read(File.join(dir, 'Gemfile.puppetcore')), 'real-source.example'
    end
    # guardrails: a blank override must also fall back to the env URL
    result = { stages: [ModuleTester::StageResult.new(name: 'bootstrap', status: 'passed', command: nil, exit_code: 0,
                                                    duration_seconds: 0, output: 'Fetching https://real-source.example/') ] }
    ModuleTester::Guardrails.new(SourceUrlOverrideTest::Stage.new).send(:enforce_private_source, result, PRIVATE, '  ')
    assert_equal 1, result[:stages].length
  ensure
    ENV.delete('PUPPET_CORE_SOURCE_URL')
  end
end
