# frozen_string_literal: true

require 'cgi'
require 'fileutils'
require 'net/http'
require 'rbconfig'
require 'securerandom'
require 'socket'
require 'uri'

module ModuleTester
  # A throwaway, loopback-only gem repository holding the two gems the harness
  # needs from the private Puppet Core source (puppet, facter), so the module's
  # `bundle install` can run with no credential in its environment. See
  # docs/isolated-bootstrap-design.md.
  #
  # Lifecycle (all steps are recorded as StageResults on the module result):
  #   private_gem_fetch / private_gem_fetch_facter  `gem fetch` from the private
  #       source, run INSIDE a Ruby process (Gem::GemRunner). The ONLY place the
  #       API key is handed to a child process: via an env var that the Ruby
  #       code reads and passes to RubyGems in-process, so the credentialed URL
  #       is never an argv element of any exec'd process (it is not visible in
  #       /proc/<pid>/cmdline or `ps`; it is still in that process's environ,
  #       which only same-user processes can read). Also registered as an
  #       extra_secret so StageRunner redacts it everywhere.
  #   private_gem_index   `gem generate_index` over the fetched gems.
  #   private_gem_server  `python3 -I -m http.server` bound to 127.0.0.1 on a
  #       free port, started in the background and polled until it serves a
  #       per-run nonce file (so a foreign listener that grabbed the port after
  #       free_port released it cannot be mistaken for our server).
  #
  # Every stage failure is a harness error (see Classifier). `stop` is
  # idempotent and safe to call on any path.
  class PrivateGemRepo
    SOURCE_ENV_VAR = 'PRIVATE_GEM_FETCH_SOURCE'
    NONCE_FILE = '.harness-nonce'
    # Runs `gem fetch <name> -v <version> --clear-sources --source <url>` inside
    # this Ruby process. <name>/<version> arrive as ARGV; the credentialed URL
    # only via the environment. Gem::GemRunner terminates through SystemExit
    # (Gem::SystemExitException), which propagates as this process's exit status.
    FETCH_SCRIPT = 'require "rubygems/gem_runner"; ' \
                   'Gem::GemRunner.new.run(["fetch", ARGV[0], "-v", ARGV[1], "--clear-sources", ' \
                   '"--source", ENV.fetch("PRIVATE_GEM_FETCH_SOURCE")])'
    DEFAULT_READY_TIMEOUT = 15
    STOP_GRACE_SECONDS = 5

    attr_reader :url

    # `server_command`: optional ->(port, repo_dir) returning an argv array;
    # defaults to python3's http.server. Exists so tests can run a real child
    # process without needing python3.
    def initialize(stage_runner, workspace_dir, profile, api_key:, source_url:,
                   ready_timeout: DEFAULT_READY_TIMEOUT, server_command: nil)
      @stage = stage_runner
      @profile = profile
      @api_key = api_key.to_s
      @source_url = source_url.to_s
      @ready_timeout = ready_timeout
      @server_command = server_command
      @repo_dir = File.expand_path(File.join(workspace_dir, '.private-gem-repo'))
      @gems_dir = File.join(@repo_dir, 'gems')
      @server_log = File.expand_path(File.join(workspace_dir, '.private-gem-server.log'))
      @pid = nil
      @url = nil
      @nonce = nil
    end

    attr_reader :repo_dir

    # Fetches, indexes and serves. Pushes each stage onto result[:stages];
    # returns true only when all of them passed (and `url` is then set). On any
    # failure it stops whatever it started and returns false.
    def prepare(result)
      FileUtils.rm_rf(@repo_dir)
      FileUtils.mkdir_p(@gems_dir)

      ok = fetch_gems(result) && build_index(result) && start_server(result)
      stop unless ok
      ok
    end

    # Idempotent: kills the server (if any) and reaps it.
    def stop
      pid = @pid
      return if pid.nil?

      @pid = nil
      @url = nil
      terminate(pid)
    end

    def self.free_port
      server = TCPServer.new('127.0.0.1', 0)
      server.addr[1]
    ensure
      server&.close
    end

    private

    def fetch_gems(result)
      gems = [['private_gem_fetch', 'puppet', @profile.fetch('puppet_core_version').to_s]]
      facter_version = @profile.fetch('facter_version', '').to_s
      gems << ['private_gem_fetch_facter', 'facter', facter_version] unless facter_version.empty?

      gems.all? do |stage_name, gem_name, version|
        stage = @stage.run_stage(
          stage_name,
          fetch_command(gem_name, version),
          @gems_dir,
          fetch_env,
          extra_secrets: [@api_key]
        )
        verify_fetched(stage, gem_name, version)
        result[:stages] << stage
        stage.status == 'passed'
      end
    end

    # `gem fetch` exits 0 even when it could not find or download the gem
    # (observed on RubyGems 3.4), so a passed stage is not proof: require the
    # .gem file itself - exactly <gem>-<version>.gem, or a platform variant
    # <gem>-<version>-<platform>.gem (never a longer version such as 8.22.40).
    def verify_fetched(stage, gem_name, version)
      return unless stage.status == 'passed'
      return if fetched_gem_present?(gem_name, version)

      stage.status = 'failed'
      stage.exit_code = 1
      stage.output = "#{stage.output}\ngem fetch exited 0 but #{gem_name}-#{version}.gem was not downloaded to #{@gems_dir}".strip
    end

    def fetched_gem_present?(gem_name, version)
      exact = "#{gem_name}-#{version}.gem"
      platform = /\A#{Regexp.escape(gem_name)}-#{Regexp.escape(version)}-[A-Za-z][^\/\\]*\.gem\z/
      Dir.children(@gems_dir).any? { |f| f == exact || f.match?(platform) }
    end

    # The credentialed source URL is read from "$PRIVATE_GEM_FETCH_SOURCE"
    # inside the Ruby process and handed to RubyGems in-process, so it is never
    # an argv element of the exec'd process (nor of the echoed command): argv is
    # only [ruby, -e, <script>, <gem>, <version>]. --clear-sources keeps
    # rubygems.org out of the lookup so the gem can only come from the private
    # source (it must precede --source). cwd is the stage's cwd (@gems_dir), as
    # `gem fetch` downloads into the current directory.
    def fetch_command(gem_name, version)
      [RbConfig.ruby, '-e', FETCH_SCRIPT, gem_name, version]
    end

    def fetch_env
      base_env.merge(SOURCE_ENV_VAR => credentialed_source_url)
    end

    def credentialed_source_url
      uri = URI.parse(@source_url)
      port = uri.port && uri.port != uri.default_port ? ":#{uri.port}" : ''
      "#{uri.scheme}://forge-key:#{CGI.escape(@api_key)}@#{uri.host}#{port}#{uri.path}"
    end

    # Everything after the fetch (index, server) gets the credential-free env
    # (inherited secret vars unset via nil, per Docker.strip_secrets_from_env!).
    def base_env
      env = ENV.to_h
      Docker.strip_secrets_from_env!(env)
      env
    end

    def build_index(result)
      stage = @stage.run_stage('private_gem_index', ['gem', 'generate_index', '-d', @repo_dir],
                               @repo_dir, base_env)
      result[:stages] << stage
      stage.status == 'passed'
    end

    def start_server(result)
      if @server_command.nil? && !@stage.command_available?('python3')
        result[:stages] << Result.failed_stage(
          'private_gem_server',
          'python3 is required to serve the private gem repository for isolated bootstrap but was not found on PATH'
        )
        return false
      end

      port = self.class.free_port
      @nonce = SecureRandom.hex(16)
      File.write(File.join(@repo_dir, NONCE_FILE), @nonce)
      command = (@server_command || method(:default_server_command)).call(port, @repo_dir)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      url = "http://127.0.0.1:#{port}"

      begin
        @pid = Process.spawn(base_env, *command, in: File::NULL, out: @server_log, err: [:child, :out])
      rescue SystemCallError => e
        result[:stages] << Result.failed_stage('private_gem_server', "Could not start #{command.first}: #{e.message}")
        return false
      end

      ready, detail = wait_until_ready(url)
      elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)
      result[:stages] << StageResult.new(
        name: 'private_gem_server',
        status: ready ? 'passed' : 'failed',
        command: command.join(' '),
        exit_code: ready ? 0 : 1,
        duration_seconds: elapsed,
        output: ready ? "Serving #{@repo_dir} at #{url}" : "#{detail}\n#{server_log_tail}".strip
      )
      @url = url if ready
      ready
    end

    def default_server_command(port, repo_dir)
      ['python3', '-I', '-m', 'http.server', port.to_s, '--bind', '127.0.0.1', '-d', repo_dir]
    end

    def wait_until_ready(url)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @ready_timeout
      loop do
        return [false, 'Server process exited before it became ready'] if exited?
        return [true, nil] if nonce_served?(url)

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          return [false, "Server did not serve the readiness nonce (/#{NONCE_FILE}) within #{@ready_timeout}s"]
        end

        sleep 0.2
      end
    end

    # Ready only when what answers is OUR server: it must return the nonce we
    # wrote into the repo dir. A bare 200 would also accept a foreign listener
    # that took the port after free_port released it.
    def nonce_served?(url)
      http = Net::HTTP.new('127.0.0.1', URI(url).port)
      http.open_timeout = 1
      http.read_timeout = 2
      response = http.get("/#{NONCE_FILE}")
      response.code == '200' && response.body.to_s.strip == @nonce
    rescue SystemCallError, IOError, Timeout::Error, Net::ProtocolError
      false
    end

    # True (and the pid is forgotten) when the server child has already exited.
    def exited?
      return true if @pid.nil?
      return false if Process.wait2(@pid, Process::WNOHANG).nil?

      @pid = nil
      true
    rescue Errno::ECHILD
      @pid = nil
      true
    end

    def terminate(pid)
      %w[TERM KILL].each do |signal|
        begin
          Process.kill(signal, pid)
        rescue Errno::ESRCH, Errno::ECHILD
          return reap(pid, 0)
        rescue Errno::EINVAL
          next # signal unsupported on this platform; try the next
        end
        return if reap(pid, STOP_GRACE_SECONDS)
      end
    end

    def reap(pid, grace)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + grace
      loop do
        return true if Process.wait2(pid, Process::WNOHANG)

        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.05
      end
    rescue Errno::ECHILD
      true
    end

    def server_log_tail
      return '' unless File.exist?(@server_log)

      File.read(@server_log).lines.last(20).join
    rescue SystemCallError
      ''
    end
  end
end
