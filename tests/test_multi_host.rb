# frozen_string_literal: true

# Run with: ruby tests/test_multi_host.rb  (stdlib minitest only, no bundle needed)
#
# Covers the multi-host acceptance plumbing (docs/multi-host-acceptance-design.md):
# Vm#write_multi_host_setfile / #configure_peers, ProvisionService#provision_many,
# Adapters' multi-host branch + list-based teardown + acceptance_rake_task, and
# the Classifier's handling of per-host stage names. No network, VM or Docker.
require 'minitest/autorun'
require 'tmpdir'
require 'yaml'
require 'json'
require 'net/http'
require_relative '../lib/module_tester'

module MultiHostHelpers
  def stage(name, status = 'passed', output = '')
    ModuleTester::StageResult.new(name: name, status: status, command: '', exit_code: status == 'passed' ? 0 : 1,
                                  duration_seconds: 0, output: output)
  end

  def host(ip, uuid)
    ModuleTester::ProvisionService::ProvisionedHost.new(ip: ip, user: 'litmus', password: 'S3cretLitmusPw', platform: 'x', uuid: uuid)
  end
end

# Records every stage invocation; answers metadata-server queries from a map.
class FakeStageRunner
  attr_reader :calls

  def initialize(internal_ips: {}, fail: [], tasks: %w[beaker])
    @internal_ips = internal_ips
    @fail = fail
    @tasks = tasks
    @calls = []
  end

  def run_stage(name, command, cwd, env, _timeout = nil, extra_secrets: [], stdin: nil)
    @calls << { name: name, command: command, cwd: cwd, env: env, stdin: stdin, extra_secrets: extra_secrets }
    status = @fail.include?(name) ? 'failed' : 'passed'
    output = if name.start_with?('configure_peers_ip_')
               "Warning: Permanently added 'x' to the list of known hosts.\n#{@internal_ips[name.delete_prefix('configure_peers_ip_')]}\n"
             else
               ''
             end
    ModuleTester::StageResult.new(name: name, status: status, command: command.join(' '), exit_code: status == 'passed' ? 0 : 1,
                                  duration_seconds: 0, output: output)
  end

  def rake_tasks(_dir, _env)
    [@tasks, ModuleTester::StageResult.new(name: 'rake_tasks', status: 'passed', command: '', exit_code: 0, duration_seconds: 0, output: '')]
  end

  def command_available?(_name)
    true
  end

  def named(prefix)
    @calls.select { |c| c[:name].start_with?(prefix) }
  end
end

class VmMultiHostTest < Minitest::Test
  include MultiHostHelpers

  def entries
    [
      { name: 'nfs-server', roles: %w[default master nfs_server], host: host('34.1.1.1', 'uuid-a'), key_path: '/w/.vm-keys/uuid-a_id_ed25519' },
      { name: 'nfs-client', roles: %w[nfs_client], host: host('34.2.2.2', 'uuid-b'), key_path: '/w/.vm-keys/uuid-b_id_ed25519' }
    ]
  end

  def platforms
    { 'nfs-server' => 'el-9-x86_64', 'nfs-client' => 'el-9-x86_64' }
  end

  def test_setfile_has_one_entry_per_host_with_name_roles_ip_key
    Dir.mktmpdir do |dir|
      path = ModuleTester::Vm.new(FakeStageRunner.new, dir).write_multi_host_setfile(entries, platforms)
      assert File.exist?(path)
      doc = YAML.safe_load(File.read(path))

      assert_equal %w[nfs-server nfs-client], doc['HOSTS'].keys
      server = doc['HOSTS']['nfs-server']
      assert_equal 'el-9-x86_64', server['platform']
      assert_equal 'none', server['hypervisor']
      assert_equal 'root', server['user']
      assert_equal '34.1.1.1', server['ip'] # external uri, not the internal peer address
      assert_equal %w[default master nfs_server], server['roles']
      assert_equal ['/w/.vm-keys/uuid-a_id_ed25519'], server['ssh']['keys']

      client = doc['HOSTS']['nfs-client']
      assert_equal %w[nfs_client], client['roles']
      assert_equal ['/w/.vm-keys/uuid-b_id_ed25519'], client['ssh']['keys']

      assert_equal 200, doc['CONFIG']['trace_limit']
      assert_equal 'foss', doc['CONFIG']['type']
    end
  end

  def test_setfile_has_no_vm_ip_when_internal_ips_not_provided
    Dir.mktmpdir do |dir|
      vm = ModuleTester::Vm.new(FakeStageRunner.new, dir)
      without = File.read(vm.write_multi_host_setfile(entries, platforms))
      explicit_nil = File.read(vm.write_multi_host_setfile(entries, platforms, internal_ips: nil))
      refute_includes without, 'vm_ip'
      assert_equal without, explicit_nil # single-VM-style callers get a byte-identical file
    end
  end

  def test_setfile_writes_vm_ip_per_host_and_keeps_external_ip
    Dir.mktmpdir do |dir|
      ips = { 'nfs-server' => '10.217.0.29', 'nfs-client' => '10.217.0.30' }
      path = ModuleTester::Vm.new(FakeStageRunner.new, dir).write_multi_host_setfile(entries, platforms, internal_ips: ips)
      doc = YAML.safe_load(File.read(path))

      assert_equal '10.217.0.29', doc['HOSTS']['nfs-server']['vm_ip']
      assert_equal '10.217.0.30', doc['HOSTS']['nfs-client']['vm_ip']
      assert_equal '34.1.1.1', doc['HOSTS']['nfs-server']['ip'] # Beaker SSH still uses the external address
      assert_equal '34.2.2.2', doc['HOSTS']['nfs-client']['ip']
    end
  end

  def test_setfile_omits_vm_ip_for_hosts_missing_from_internal_ips
    Dir.mktmpdir do |dir|
      path = ModuleTester::Vm.new(FakeStageRunner.new, dir).write_multi_host_setfile(entries, platforms, internal_ips: { 'nfs-server' => '10.0.0.1' })
      doc = YAML.safe_load(File.read(path))
      assert_equal '10.0.0.1', doc['HOSTS']['nfs-server']['vm_ip']
      refute doc['HOSTS']['nfs-client'].key?('vm_ip')
    end
  end

  def test_setfile_rejects_non_ipv4_internal_ips
    bad = ['10.0.0.1 evil', "10.0.0.1\n", '999.1.1.1', '10.0.0', '10.0.0.1.5', '::1', '010.0.0.1', '', 'nfs: {x: 1}', 5, ['10.0.0.1']]
    Dir.mktmpdir do |dir|
      vm = ModuleTester::Vm.new(FakeStageRunner.new, dir)
      bad.each do |value|
        assert_raises(ArgumentError, value.inspect) do
          vm.write_multi_host_setfile(entries, platforms, internal_ips: { 'nfs-server' => value })
        end
      end
      assert_empty Dir.glob(File.join(dir, '.beaker-setfiles', '*')), 'nothing may be written for a rejected address'
    end
  end

  def test_single_vm_setfile_is_unchanged_and_has_no_vm_ip
    Dir.mktmpdir do |dir|
      path = ModuleTester::Vm.new(FakeStageRunner.new, dir).write_vm_setfile(host('34.1.1.1', 'uuid-a'), '/k', 'el-9-x86_64')
      doc = YAML.safe_load(File.read(path))
      assert_equal %w[gcp-vm], doc['HOSTS'].keys
      refute doc['HOSTS']['gcp-vm'].key?('vm_ip')
      assert_equal '34.1.1.1', doc['HOSTS']['gcp-vm']['ip']
    end
  end

  def test_setfile_never_contains_the_litmus_password
    Dir.mktmpdir do |dir|
      path = ModuleTester::Vm.new(FakeStageRunner.new, dir).write_multi_host_setfile(entries, platforms)
      refute_includes File.read(path), 'S3cretLitmusPw'
      refute_includes File.read(path), 'litmus'
    end
  end

  def test_for_host_suffixes_stage_names
    stage = FakeStageRunner.new
    ModuleTester::Vm.new(stage, '/w').for_host('nfs-client').run_vm_setup_commands(host('1.1.1.1', 'u'), '/k', ['echo hi'])
    assert_equal ['vm_setup_commands_nfs-client'], stage.calls.map { |c| c[:name] }
  end

  def test_for_host_rejects_invalid_names
    vm = ModuleTester::Vm.new(FakeStageRunner.new, '/w')
    ["a\nb", '../x', 'a/b', 'NFS', '', '1host', 'a_b', "a#{'b' * 63}", nil, 5].each do |name|
      assert_raises(ArgumentError, name.inspect) { vm.for_host(name) }
    end
    vm.for_host("a#{'b' * 62}") # longest valid name is fine
  end

  def test_configure_peers_reads_internal_ip_from_metadata_server_then_writes_hosts_everywhere
    stage = FakeStageRunner.new(internal_ips: { 'nfs-server' => '10.217.0.29', 'nfs-client' => '10.217.0.30' })
    stages, ok = ModuleTester::Vm.new(stage, '/w').configure_peers(entries, '/mod')

    assert ok
    assert_equal 4, stages.length

    query = stage.named('configure_peers_ip_nfs-server').first[:command]
    assert_includes query.last, 'http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/ip'
    assert_includes query.last, "-H 'Metadata-Flavor: Google'"
    assert_includes query, 'root@34.1.1.1' # SSH goes to the external uri

    entries.each do |e|
      script = stage.named("configure_peers_#{e[:name]}").first[:stdin]
      assert_includes script, "hostnamectl set-hostname #{e[:name]}"
      assert_includes script, "10.217.0.29 nfs-server\n"
      assert_includes script, "10.217.0.30 nfs-client\n"
      assert_includes script, '# BEGIN harness-peers'
      refute_includes script, '34.1.1.1', 'external addresses must not be written to /etc/hosts'
    end
  end

  def test_configure_peers_returns_internal_addresses_by_host_name
    stage = FakeStageRunner.new(internal_ips: { 'nfs-server' => '10.217.0.29', 'nfs-client' => '10.217.0.30' })
    _stages, ok, addresses = ModuleTester::Vm.new(stage, '/w').configure_peers(entries, '/mod')
    assert ok
    assert_equal({ 'nfs-server' => '10.217.0.29', 'nfs-client' => '10.217.0.30' }, addresses)
  end

  def test_configure_peers_rejects_out_of_range_ipv4_from_metadata_server
    stage = FakeStageRunner.new(internal_ips: { 'nfs-server' => '999.1.1.1', 'nfs-client' => '10.0.0.2' })
    stages, ok, addresses = ModuleTester::Vm.new(stage, '/w').configure_peers(entries, '/mod')
    refute ok
    assert_nil addresses
    assert_equal 'failed', stages.last.status
    assert_empty stage.named('configure_peers_nfs-')
  end

  def test_configure_peers_fails_when_no_ipv4_comes_back
    stage = FakeStageRunner.new(internal_ips: {})
    stages, ok = ModuleTester::Vm.new(stage, '/w').configure_peers(entries, '/mod')
    refute ok
    assert_equal 'failed', stages.last.status
    assert_empty stage.named('configure_peers_nfs-')  # no host was configured
  end

  def test_configure_peers_stops_at_first_failing_stage
    stage = FakeStageRunner.new(internal_ips: { 'nfs-server' => '10.0.0.1', 'nfs-client' => '10.0.0.2' }, fail: ['configure_peers_nfs-server'])
    stages, ok = ModuleTester::Vm.new(stage, '/w').configure_peers(entries, '/mod')
    refute ok
    assert_equal 'configure_peers_nfs-server', stages.last.name
    assert_empty stage.named('configure_peers_nfs-client')
  end
end

# Subclass overriding only the HTTP layer, so provision/provision_many run for real.
class ScriptedProvisionService < ModuleTester::ProvisionService
  attr_reader :requests

  # responses: array of [code, uuid_or_nil]; one is consumed per POST.
  def initialize(responses)
    super(service_url: 'http://service.invalid/v1/provision')
    @responses = responses
    @requests = []
  end

  private

  def post(body)
    @requests << JSON.parse(body)
    code, uuid = @responses.shift
    return response(Net::HTTPInternalServerError, code.to_s, 'boom') unless code == 200

    inventory = { 'groups' => [{ 'targets' => [{
      'uri' => "34.0.0.#{uuid.to_s.sub('uuid-', '').to_i}",
      'config' => { 'ssh' => { 'user' => 'litmus', 'password' => 'pw' } },
      'facts' => { 'platform' => 'rocky-9', 'uuid' => uuid }
    }] }] }
    response(Net::HTTPOK, '200', YAML.dump(inventory))
  end

  def response(klass, code, body)
    klass.new('1.1', code, 'msg').tap do |r|
      r.instance_variable_set(:@body, body)
      r.instance_variable_set(:@read, true)
    end
  end
end

class ProvisionManyTest < Minitest::Test
  IMAGES = %w[rocky-linux-cloud/rocky-linux-9] * 3

  def test_three_distinct_vms_make_three_sequential_single_vm_requests
    svc = ScriptedProvisionService.new([[200, 'uuid-1'], [200, 'uuid-2'], [200, 'uuid-3']])
    hosts, stages = svc.provision_many(IMAGES, run_url: 'https://api.github.com/repos/o/r/actions/runs/1', names: %w[a b c])

    assert_equal %w[uuid-1 uuid-2 uuid-3], hosts.map(&:uuid)
    assert_equal %w[provision_vm_a provision_vm_b provision_vm_c], stages.map(&:name)
    assert(stages.all? { |s| s.status == 'passed' })
    assert_equal 3, svc.requests.length
    assert(svc.requests.all? { |r| r['VMs'].length == 1 }, 'must never batch: the service returns one VM listed twice')
  end

  def test_default_stage_labels_when_names_are_omitted
    svc = ScriptedProvisionService.new([[200, 'uuid-1'], [200, 'uuid-2']])
    _hosts, stages = svc.provision_many(IMAGES.first(2), run_url: 'u')
    assert_equal %w[provision_vm_host1 provision_vm_host2], stages.map(&:name)
  end

  def test_duplicate_uuid_is_retried_and_not_counted_twice
    svc = ScriptedProvisionService.new([[200, 'uuid-1'], [200, 'uuid-1'], [200, 'uuid-2']])
    hosts, stages = svc.provision_many(IMAGES.first(2), run_url: 'u', names: %w[a b])

    assert_equal %w[uuid-1 uuid-2], hosts.map(&:uuid)
    assert_equal 3, svc.requests.length
    assert_includes stages.last.output, 'after 1 duplicate response(s)'
  end

  def test_persistent_duplicates_give_up_but_keep_the_created_host
    max = ModuleTester::ProvisionService::MAX_DUPLICATE_RETRIES
    svc = ScriptedProvisionService.new([[200, 'uuid-1']] + [[200, 'uuid-1']] * (max + 1))
    hosts, stages = svc.provision_many(IMAGES.first(2), run_url: 'u', names: %w[a b])

    assert_equal %w[uuid-1], hosts.map(&:uuid)
    assert_equal 'failed', stages.last.status
    assert_equal 'provision_vm_b', stages.last.name
    assert_equal 1 + 1 + max, svc.requests.length # bounded
  end

  def test_failure_on_third_host_still_returns_the_first_two
    svc = ScriptedProvisionService.new([[200, 'uuid-1'], [200, 'uuid-2'], [500, nil]])
    hosts, stages = svc.provision_many(IMAGES, run_url: 'u', names: %w[a b c])

    assert_equal %w[uuid-1 uuid-2], hosts.map(&:uuid)
    assert_equal %w[passed passed failed], stages.map(&:status)
    assert_equal 'provision_vm_c', stages.last.name
    assert_equal 3, svc.requests.length # stops after the failure
  end

  def test_first_host_failure_returns_no_hosts
    hosts, stages = ScriptedProvisionService.new([[500, nil]]).provision_many(IMAGES, run_url: 'u')
    assert_empty hosts
    assert_equal ['failed'], stages.map(&:status)
  end

  def test_single_vm_provision_is_unchanged
    host, stage = ScriptedProvisionService.new([[200, 'uuid-7']]).provision('debian-12', run_url: 'u')
    assert_equal 'uuid-7', host.uuid
    assert_equal 'provision_vm', stage.name
  end
end

class FakeProvisionService
  attr_reader :torn_down, :provision_many_calls

  # raise_after: [count, exception]: after announcing `count` hosts through
  # on_provisioned, raise `exception` instead of returning (a cancelled job
  # killing the process mid-loop: the return value is never delivered).
  def initialize(hosts: nil, stages: nil, raise_on: [], raise_after: nil)
    @hosts = hosts
    @stages = stages
    @raise_on = raise_on
    @raise_after = raise_after
    @torn_down = []
    @provision_many_calls = []
  end

  def provision_many(images, run_url:, names: nil, on_provisioned: nil)
    @provision_many_calls << { images: images, run_url: run_url, names: names }
    Array(@hosts).each_with_index do |created, index|
      on_provisioned&.call(created)
      raise @raise_after.last if @raise_after && index + 1 == @raise_after.first
    end
    [@hosts, @stages]
  end

  def provision(_image, run_url:)
    [@hosts.first, ModuleTester::StageResult.new(name: 'provision_vm', status: 'passed', command: nil, exit_code: 0, duration_seconds: 0, output: '')]
  end

  def teardown(uuid)
    raise 'boom' if @raise_on.include?(uuid)

    @torn_down << uuid
    ModuleTester::StageResult.new(name: 'teardown_vm', status: 'passed', command: nil, exit_code: 0, duration_seconds: 0, output: "Teardown succeeded for #{uuid}")
  end
end

# Per-host Vm methods stubbed; configure_peers/write_multi_host_setfile are the real ones.
class FakeVm < ModuleTester::Vm
  attr_reader :prepared

  def initialize(stage, workspace, fail_prepare_on: nil)
    super(stage, workspace)
    @prepared = []
    @fail_prepare_on = fail_prepare_on
  end

  def for_host(name)
    HostVm.new(name, @prepared, @fail_prepare_on, @workspace_dir)
  end

  class HostVm
    def initialize(name, log, fail_prepare_on, workspace)
      @name = name
      @log = log
      @fail = fail_prepare_on
      @workspace = workspace
    end

    def prepare_vm(host, _module_dir)
      @log << @name
      st = ModuleTester::StageResult.new(name: "prepare_vm_verify_root_#{@name}", status: @fail == @name ? 'failed' : 'passed',
                                         command: '', exit_code: 0, duration_seconds: 0, output: 'root')
      [@fail == @name ? nil : File.join(@workspace, "#{host.uuid}_key"), st]
    end

    def install_puppet_core_vm(*)
      ModuleTester::StageResult.new(name: "install_puppet_core_vm_#{@name}", status: 'passed', command: '', exit_code: 0, duration_seconds: 0, output: '')
    end

    def run_vm_setup_commands(*)
      nil
    end

    def write_fact_overrides(*)
      nil
    end
  end
end

class AdaptersAcceptanceTest < Minitest::Test
  include MultiHostHelpers

  HOST_SPECS = [
    { 'name' => 'nfs-server', 'image' => 'rocky-linux-cloud/rocky-linux-9', 'roles' => %w[default master nfs_server] },
    { 'name' => 'nfs-server2', 'image' => 'rocky-linux-cloud/rocky-linux-9', 'roles' => %w[nfs_server] },
    { 'name' => 'nfs-client', 'image' => 'rocky-linux-cloud/rocky-linux-9', 'roles' => %w[nfs_client] }
  ].freeze
  PROFILE = { 'puppet_major' => 8 }.freeze
  PEER_IPS = { 'nfs-server' => '10.0.0.1', 'nfs-server2' => '10.0.0.2', 'nfs-client' => '10.0.0.3' }.freeze

  def setup
    @saved_env = ENV.to_h
    ENV['PUPPET_CORE_API_KEY'] = 'k-sekret-api-key'
    ENV['GITHUB_REPOSITORY'] = 'puppetlabs/x'
    ENV['GITHUB_RUN_ID'] = '42'
    @tmp = Dir.mktmpdir
    @module_dir = File.join(@tmp, 'mod')
    FileUtils.mkdir_p(@module_dir)
    File.write(File.join(@module_dir, 'Rakefile'), '')
  end

  def teardown
    FileUtils.rm_rf(@tmp)
    ENV.replace(@saved_env)
  end

  def created_hosts(count = 3)
    (1..count).map { |i| host("34.0.0.#{i}", "uuid-#{i}") }
  end

  def provisioned(count = 3)
    stages = (1..count).map { |i| stage("provision_vm_h#{i}") }
    [created_hosts(count), stages]
  end

  def build(options, provision_service:, tasks: %w[beaker], vm: nil)
    @stage = FakeStageRunner.new(internal_ips: { 'nfs-server' => '10.0.0.1', 'nfs-server2' => '10.0.0.2', 'nfs-client' => '10.0.0.3' }, tasks: tasks)
    @vm = vm || FakeVm.new(@stage, @tmp)
    base = { test_mode: 'acceptance', allow_acceptance: true, provisioner: 'gcp', vm_hosts: [], acceptance_rake_task: nil }
    ModuleTester::Adapters.new(@stage, nil, @vm, provision_service, base.merge(options))
  end

  def run_adapters(adapters)
    result = ModuleTester::Result.build('mod', 'main', '8-latest-maintained', 'acceptance')
    result[:capability] = { 'has_acceptance' => true }
    adapters.run(@module_dir, {}, PROFILE, result)
    result
  end

  def acceptance_call
    @stage.calls.find { |c| c[:name] == 'acceptance' }
  end

  def test_multi_host_success_runs_configured_rake_task_and_tears_down_every_uuid
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    result = run_adapters(build({ vm_hosts: HOST_SPECS, acceptance_rake_task: 'beaker:suites[default,harness-multihost]',
                                  beaker_env: { 'BEAKER_provision' => 'no' } }, provision_service: svc))

    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
    assert_equal ['bundle', 'exec', 'rake', 'beaker:suites[default,harness-multihost]'], acceptance_call[:command]
    env = acceptance_call[:env]
    assert_equal 'none', env['BEAKER_HYPERVISOR']
    assert_equal 'preinstalled', env['BEAKER_PUPPET_COLLECTION']
    assert_equal 'no', env['BEAKER_provision']
    assert_equal %w[nfs-server nfs-server2 nfs-client], @vm.prepared
    assert_equal HOST_SPECS.map { |h| h['image'] }, svc.provision_many_calls.first[:images]
    assert_equal %w[nfs-server nfs-server2 nfs-client], svc.provision_many_calls.first[:names]
    assert_equal 3, result[:stages].count { |s| s.name == 'teardown_vm' }

    nodeset = File.join(@module_dir, 'spec', 'acceptance', 'nodesets', 'harness-multihost.yml')
    assert File.exist?(nodeset)
    assert_equal %w[nfs-server nfs-server2 nfs-client], YAML.safe_load(File.read(nodeset))['HOSTS'].keys
    assert_equal File.read(env['BEAKER_SETFILE']), File.read(nodeset) # the harness nodeset IS the generated setfile

    # configure_peers' internal addresses flow through to vm_ip; ip stays the external uri.
    hosts_doc = YAML.safe_load(File.read(nodeset))['HOSTS']
    assert_equal PEER_IPS, hosts_doc.transform_values { |h| h['vm_ip'] }
    assert_equal %w[34.0.0.1 34.0.0.2 34.0.0.3], hosts_doc.values.map { |h| h['ip'] }
  end

  def test_without_rake_task_no_nodeset_is_written_and_plain_beaker_runs
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc))

    assert_equal ['bundle', 'exec', 'rake', 'beaker'], acceptance_call[:command]
    refute File.exist?(File.join(@module_dir, 'spec', 'acceptance', 'nodesets', 'harness-multihost.yml'))
  end

  def test_partial_provisioning_failure_tears_down_the_hosts_already_created
    hosts, = provisioned(2)
    stages = [stage('provision_vm_nfs-server'), stage('provision_vm_nfs-server2'), stage('provision_vm_nfs-client', 'failed', 'HTTP 500')]
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    result = run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc))

    assert_equal %w[uuid-1 uuid-2], svc.torn_down
    assert_nil acceptance_call
    assert_equal 'harness_error', ModuleTester::Classifier.resolve_state(result, { test_mode: 'acceptance' })
  end

  def test_prepare_failure_on_second_host_tears_down_all_three
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    vm = FakeVm.new(FakeStageRunner.new, @tmp, fail_prepare_on: 'nfs-server2')
    result = run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: vm))

    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
    assert_nil acceptance_call
    assert_equal %w[nfs-server nfs-server2], vm.prepared # host 3 never prepared
    assert_equal 'harness_error', ModuleTester::Classifier.resolve_state(result, { test_mode: 'acceptance' })
  end

  def test_exception_during_setup_still_tears_down_everything
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    exploding = FakeVm.new(@stage = FakeStageRunner.new, @tmp)
    def exploding.configure_peers(*)
      raise 'ssh exploded'
    end
    result = run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: exploding))

    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
    assert(result[:stages].any? { |s| s.name == 'multi_host_setup' && s.output.include?('ssh exploded') })
  end

  def test_one_failing_teardown_does_not_skip_the_rest
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages, raise_on: ['uuid-1'])
    run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc))
    assert_equal %w[uuid-2 uuid-3], svc.torn_down
  end

  def test_existing_upstream_nodeset_is_never_overwritten
    nodeset = File.join(@module_dir, 'spec', 'acceptance', 'nodesets', 'harness-multihost.yml')
    FileUtils.mkdir_p(File.dirname(nodeset))
    File.write(nodeset, 'upstream: true')
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    result = run_adapters(build({ vm_hosts: HOST_SPECS, acceptance_rake_task: 'beaker:suites[default,harness-multihost]' }, provision_service: svc))

    assert_equal 'upstream: true', File.read(nodeset)
    assert_nil acceptance_call
    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
    assert(result[:stages].any? { |s| s.name == 'write_multi_host_setfile' && s.status == 'failed' })
  end

  def test_unmapped_image_fails_before_anything_is_provisioned
    specs = HOST_SPECS.map(&:dup)
    specs[2]['image'] = 'no-such-image'
    svc = FakeProvisionService.new(hosts: created_hosts, stages: [])
    result = run_adapters(build({ vm_hosts: specs }, provision_service: svc))

    assert_empty svc.provision_many_calls
    assert_empty svc.torn_down
    assert(result[:stages].any? { |s| s.name == 'provision_vm' && s.status == 'failed' && s.output.include?('no-such-image') })
  end

  def test_missing_api_key_fails_before_provisioning
    ENV.delete('PUPPET_CORE_API_KEY')
    svc = FakeProvisionService.new(hosts: created_hosts, stages: [])
    run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc))
    assert_empty svc.provision_many_calls
  end

  # ---- single-VM path: identical behaviour with the list-based teardown ----

  def single_vm(svc, extra = {})
    fake_vm = Object.new
    def fake_vm.prepare_vm(host, _dir) = ["/k/#{host.uuid}", ModuleTester::StageResult.new(name: 'prepare_vm_verify_root', status: 'passed', command: '', exit_code: 0, duration_seconds: 0, output: 'root')]
    def fake_vm.install_puppet_core_vm(*) = ModuleTester::StageResult.new(name: 'install_puppet_core_vm', status: 'passed', command: '', exit_code: 0, duration_seconds: 0, output: '')
    def fake_vm.run_vm_setup_commands(*) = nil
    def fake_vm.write_fact_overrides(*) = nil
    def fake_vm.write_vm_setfile(host, _key, _platform) = "/setfile/#{host.uuid}.yml"
    build({ vm_image: 'rocky-linux-cloud/rocky-linux-9' }.merge(extra), provision_service: svc, vm: fake_vm)
  end

  def test_single_vm_path_tears_down_exactly_one_uuid_and_runs_plain_beaker
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    result = run_adapters(single_vm(svc))

    assert_equal ['uuid-1'], svc.torn_down
    assert_empty svc.provision_many_calls
    assert_equal ['bundle', 'exec', 'rake', 'beaker'], acceptance_call[:command]
    assert_equal 1, result[:stages].count { |s| s.name == 'teardown_vm' }
  end

  def test_single_vm_provision_failure_means_no_teardown
    svc = FakeProvisionService.new(hosts: [], stages: [])
    def svc.provision(_image, run_url:)
      [nil, ModuleTester::StageResult.new(name: 'provision_vm', status: 'failed', command: nil, exit_code: 1, duration_seconds: 0, output: 'no')]
    end
    run_adapters(single_vm(svc))
    assert_empty svc.torn_down
  end

  def test_rake_task_gate_is_only_relaxed_when_a_task_is_configured
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    run_adapters(single_vm(svc))
    assert acceptance_call # 'beaker' listed: runs

    svc2 = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    adapters = build({ vm_image: 'rocky-linux-cloud/rocky-linux-9' }, provision_service: svc2, tasks: %w[spec])
    run_adapters(adapters)
    assert_nil acceptance_call, "no 'beaker' task and no acceptance_rake_task: still skipped"

    svc3 = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    adapters = single_vm(svc3, acceptance_rake_task: 'beaker:suites[default]')
    adapters.instance_variable_get(:@stage).instance_variable_set(:@tasks, %w[spec])
    run_adapters(adapters)
    assert_equal ['bundle', 'exec', 'rake', 'beaker:suites[default]'], acceptance_call[:command]
  end
end

class ClassifierPerHostTest < Minitest::Test
  include MultiHostHelpers

  def state(*stages)
    ModuleTester::Classifier.resolve_state({ auth_status: 'ok', stages: stages }, { test_mode: 'acceptance' })
  end

  def test_failed_per_host_harness_stages_are_harness_errors
    %w[provision_vm_nfs-client prepare_vm_wait_ssh_nfs-server2 install_puppet_core_vm_h1 vm_setup_commands_a
       configure_peers_ip_nfs-client configure_peers_nfs-server multi_host_setup write_multi_host_setfile].each do |name|
      assert_equal 'harness_error', state(stage(name, 'failed'), stage('acceptance', 'failed', 'x')), name
    end
  end

  def test_passed_per_host_stages_do_not_mask_a_real_acceptance_result
    passed = [stage('provision_vm_a'), stage('configure_peers_a')]
    assert_equal 'compatible', state(*passed, stage('acceptance'))
    assert_equal 'not_compatible', state(*passed, stage('acceptance', 'failed', 'spec failure'))
  end

  def test_unrelated_suffixed_names_are_not_swallowed
    assert_equal 'not_compatible', state(stage('teardown_vm_x', 'failed'), stage('acceptance', 'failed', 'spec failure'))
  end
end

# ---- Jean-Luc coverage additions: docker regression + hardening gaps ----
class AdaptersGapTest < AdaptersAcceptanceTest
  # Inherit helpers/setup but not the parent's test methods.
  undef_method(*AdaptersAcceptanceTest.public_instance_methods(false).grep(/\Atest_/))

  def test_docker_path_never_touches_provision_service_or_teardown
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    adapters = build({ provisioner: 'docker', vm_hosts: HOST_SPECS }, provision_service: svc)
    def adapters.prepare_docker_acceptance_env(env, _result, _profile) = env.dup
    result = run_adapters(adapters)

    assert_empty svc.provision_many_calls
    assert_empty svc.torn_down
    assert_equal 0, result[:stages].count { |s| s.name.start_with?('teardown_vm') }
    assert_equal ['bundle', 'exec', 'rake', 'beaker'], acceptance_call[:command]
    refute_includes acceptance_call[:env].fetch('BEAKER_HYPERVISOR', ''), 'none'
  end

  def test_empty_vm_hosts_uses_single_vm_path_even_with_rake_task
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    run_adapters(single_vm(svc, vm_hosts: [], acceptance_rake_task: 'beaker:suites[default,x]'))
    assert_empty svc.provision_many_calls
    assert_equal ['uuid-1'], svc.torn_down
    refute File.exist?(File.join(@module_dir, ModuleTester::Adapters::HARNESS_NODESET)), 'single-VM path must not write a nodeset'
  end

  def test_blank_acceptance_rake_task_is_treated_as_unset
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    run_adapters(single_vm(svc, acceptance_rake_task: '   '))
    assert_equal ['bundle', 'exec', 'rake', 'beaker'], acceptance_call[:command]
  end

  def test_secrets_are_stripped_from_multi_host_acceptance_env
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc))
    refute(acceptance_call[:env].values.any? { |v| v.to_s.include?('k-sekret-api-key') })
    # Stripped keys are set to nil (not deleted) so spawn unsets them in the child.
    assert_nil acceptance_call[:env]['PUPPET_CORE_API_KEY']
  end

  def test_duplicate_host_names_fail_before_provisioning
    specs = HOST_SPECS.map(&:dup)
    specs[1]['name'] = specs[0]['name']
    svc = FakeProvisionService.new(hosts: created_hosts, stages: [])
    result = run_adapters(build({ vm_hosts: specs }, provision_service: svc))
    assert_empty svc.provision_many_calls
    assert(result[:stages].any? { |s| s.name == 'provision_vm' && s.status == 'failed' && s.output.include?('Duplicate') })
  end

  def test_fewer_hosts_than_requested_is_failure_and_tears_down_created
    hosts, = provisioned(2)
    svc = FakeProvisionService.new(hosts: hosts, stages: [stage('provision_vm_a')]) # no failed stage reported
    run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc))
    assert_equal %w[uuid-1 uuid-2], svc.torn_down
    assert_nil acceptance_call
  end

  # A non-StandardError (Interrupt/SignalException from a cancelled CI job)
  # raised during multi-host prep must not lose the already-created VMs: the
  # uuids are recorded as each VM is created, so run_acceptance's ensure sees them.
  def test_interrupt_during_setup_still_tears_down_created_vms
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    vm = FakeVm.new(FakeStageRunner.new, @tmp)
    def vm.configure_peers(*) = raise(Interrupt)
    assert_raises(Interrupt) { run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: vm)) }
    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
  end

  def test_interrupt_in_the_middle_of_provisioning_tears_down_hosts_created_so_far
    # provision_many never returns here; only the incremental callback knows hosts 1-2.
    svc = FakeProvisionService.new(hosts: created_hosts(2), stages: [], raise_after: [2, Interrupt.new])
    assert_raises(Interrupt) { run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc)) }
    assert_equal %w[uuid-1 uuid-2], svc.torn_down
  end

  def test_interrupt_during_per_host_prep_tears_down_all_created_vms
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    vm = FakeVm.new(FakeStageRunner.new, @tmp)
    vm.singleton_class.send(:define_method, :for_host) { |_name| raise SignalException, 'TERM' }
    assert_raises(SignalException) { run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: vm)) }
    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
  end

  def test_teardown_after_interrupt_still_skips_nothing_when_one_uuid_fails
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages, raise_on: ['uuid-2'])
    vm = FakeVm.new(FakeStageRunner.new, @tmp)
    def vm.configure_peers(*) = raise(Interrupt)
    assert_raises(Interrupt) { run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: vm)) }
    assert_equal %w[uuid-1 uuid-3], svc.torn_down
  end

  def test_host_without_a_uuid_is_a_failed_provisioning_stage
    hosts = [host('34.0.0.1', 'uuid-1'), host('34.0.0.2', nil), host('34.0.0.3', 'uuid-3')]
    svc = FakeProvisionService.new(hosts: hosts, stages: [stage('provision_vm_a')])
    result = run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc))

    assert(result[:stages].any? { |s| s.name == 'provision_vm' && s.status == 'failed' && s.output.include?('no uuid') })
    assert_equal %w[uuid-1 uuid-3], svc.torn_down # everything that CAN be torn down is
    assert_nil acceptance_call
    assert_empty @vm.prepared
  end

  # Dotted BEAKER_FACTER_<a.b> overrides need Vm#write_fact_overrides (the
  # single-VM path calls it); the multi-host path must do the same on every host.
  def test_dotted_beaker_facter_is_written_on_every_multi_host_vm
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    vm = FakeVm.new(FakeStageRunner.new(internal_ips: PEER_IPS), @tmp)
    called = []

    vm.singleton_class.send(:define_method, :for_host) do |name|
      hv = FakeVm::HostVm.new(name, [], nil, @workspace_dir)
      hv.define_singleton_method(:write_fact_overrides) { |h, key, env| called << [name, h.uuid, key, env]; nil }
      hv
    end
    beaker_env = { 'BEAKER_FACTER_memory.system.total' => '300 MiB' }
    run_adapters(build({ vm_hosts: HOST_SPECS, beaker_env: beaker_env }, provision_service: svc, vm: vm))

    assert_equal %w[nfs-server nfs-server2 nfs-client], called.map(&:first)
    assert_equal %w[uuid-1 uuid-2 uuid-3], called.map { |c| c[1] } # each host gets its own host...
    assert_equal(%w[uuid-1_key uuid-2_key uuid-3_key], called.map { |c| File.basename(c[2]) }) # ...and its own key
    assert(called.all? { |c| c[3] == beaker_env })
    assert acceptance_call, 'passing fact-override stages must not stop the run'
  end

  def test_failed_fact_override_stage_stops_setup_and_tears_down_everything
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    vm = FakeVm.new(FakeStageRunner.new, @tmp)
    seen = []
    vm.singleton_class.send(:define_method, :for_host) do |name|
      hv = FakeVm::HostVm.new(name, [], nil, @workspace_dir)
      hv.define_singleton_method(:write_fact_overrides) do |*_a|
        seen << name
        [ModuleTester::StageResult.new(name: "write_fact_overrides_#{name}", status: name == 'nfs-server2' ? 'failed' : 'passed',
                                       command: '', exit_code: 0, duration_seconds: 0, output: '')]
      end
      hv
    end
    result = run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: vm))

    assert_equal %w[nfs-server nfs-server2], seen # host 3 never reached
    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
    assert_nil acceptance_call
    assert(result[:stages].any? { |s| s.name == 'write_fact_overrides_nfs-server2' && s.status == 'failed' })
  end

  # ---- nodeset write hardening (untrusted module may plant symlinks) ----

  def symlinks_supported?
    probe = File.join(@tmp, 'probe-link')
    File.symlink(File.join(@tmp, 'probe-target'), probe)
    true
  rescue NotImplementedError, Errno::EACCES, Errno::EPERM
    false
  end

  # A dangling symlink at the nodeset path: File.exist? is false for it, so the
  # old code wrote THROUGH the link, outside the module dir.
  def test_dangling_symlink_nodeset_is_not_written_through
    skip 'symlinks unavailable on this platform (covered by the stubbed test below)' unless symlinks_supported?
    dest = File.join(@module_dir, ModuleTester::Adapters::HARNESS_NODESET)
    FileUtils.mkdir_p(File.dirname(dest))
    outside = File.join(@tmp, 'outside.yml')
    File.symlink(outside, dest)
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    result = run_adapters(build({ vm_hosts: HOST_SPECS, acceptance_rake_task: 'beaker:suites[default,harness-multihost]' }, provision_service: svc))

    refute File.exist?(outside)
    assert File.symlink?(dest), 'the planted link must be left alone'
    assert_nil acceptance_call
    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
    assert(result[:stages].any? { |s| s.name == 'write_multi_host_setfile' && s.status == 'failed' })
  end

  def test_symlinked_nodesets_dir_pointing_outside_the_module_is_refused
    skip 'symlinks unavailable on this platform (covered by the stubbed test below)' unless symlinks_supported?
    outside_dir = File.join(@tmp, 'outside-dir')
    FileUtils.mkdir_p(outside_dir)
    link = File.join(@module_dir, File.dirname(ModuleTester::Adapters::HARNESS_NODESET))
    FileUtils.mkdir_p(File.dirname(link))
    File.symlink(outside_dir, link)
    result = write_nodeset

    refute result[:ok]
    assert_empty Dir.children(outside_dir)
    assert(result[:result][:stages].any? { |s| s.name == 'write_multi_host_setfile' && s.status == 'failed' && s.output.include?('outside the module') })
  end

  def test_symlinked_nodesets_dir_pointing_inside_the_module_still_works
    skip 'symlinks unavailable on this platform (covered by the stubbed test below)' unless symlinks_supported?
    real_dir = File.join(@module_dir, 'nodesets') # SIMP-style: a shared dir inside the module
    FileUtils.mkdir_p(real_dir)
    link = File.join(@module_dir, File.dirname(ModuleTester::Adapters::HARNESS_NODESET))
    FileUtils.mkdir_p(File.dirname(link))
    File.symlink(real_dir, link)
    result = write_nodeset

    assert result[:ok], result[:result][:stages].map(&:output).inspect
    assert_equal 'HOSTS: {}', File.read(File.join(real_dir, 'harness-multihost.yml'))
  end

  # Calls write_harness_nodeset directly. Returns { ok:, result: }.
  def write_nodeset
    setfile = File.join(@tmp, 'generated.yml')
    File.write(setfile, 'HOSTS: {}')
    adapters = build({ vm_hosts: HOST_SPECS, acceptance_rake_task: 'beaker:suites[default,harness-multihost]' }, provision_service: FakeProvisionService.new)
    result = ModuleTester::Result.build('mod', 'main', '8-latest-maintained', 'acceptance')
    { ok: adapters.send(:write_harness_nodeset, @module_dir, setfile, result), result: result }
  end

  # Same logic without needing real symlinks (they cannot be created on this
  # Windows host): File.symlink? / File.realpath are stubbed.
  def test_stubbed_dangling_symlink_at_the_nodeset_path_is_refused
    dest = File.join(@module_dir, ModuleTester::Adapters::HARNESS_NODESET)
    FileUtils.mkdir_p(File.dirname(dest))
    out = File.symlink?(dest) # real value, false
    refute out
    result = with_file_stub(:symlink?, ->(path) { path == dest }) { write_nodeset }

    refute result[:ok]
    refute File.exist?(dest), 'nothing may be created at (or through) the link path'
    assert(result[:result][:stages].any? { |s| s.name == 'write_multi_host_setfile' && s.status == 'failed' && s.output.include?('already exists') })
  end

  # minitest 6 dropped minitest/mock, so swap a File singleton method by hand for the block.
  def with_file_stub(name, callable)
    original = File.method(name)
    File.singleton_class.send(:define_method, name) { |*args| callable.call(*args) }
    yield
  ensure
    File.singleton_class.send(:define_method, name, original)
  end

  def realpath_stub(mapping)
    original = File.method(:realpath)
    ->(path, *rest) { mapping.fetch(path) { original.call(path, *rest) } }
  end

  def test_stubbed_nodesets_dir_resolving_outside_the_module_is_refused
    nodesets = File.dirname(File.join(@module_dir, ModuleTester::Adapters::HARNESS_NODESET))
    FileUtils.mkdir_p(nodesets)
    ['/elsewhere/nodesets', '/real/mod-evil/nodesets', '/'].each do |resolved|
      result = with_file_stub(:realpath, realpath_stub(@module_dir => '/real/mod', nodesets => resolved)) { write_nodeset }
      refute result[:ok], resolved
      assert(result[:result][:stages].any? { |s| s.status == 'failed' && s.output.include?('outside the module') }, resolved)
      refute File.exist?(File.join(nodesets, 'harness-multihost.yml')), resolved
    end
  end

  def test_stubbed_nodesets_dir_resolving_inside_the_module_is_allowed
    nodesets = File.dirname(File.join(@module_dir, ModuleTester::Adapters::HARNESS_NODESET))
    FileUtils.mkdir_p(nodesets)
    ['/real/mod/nodesets', '/real/mod'].each do |resolved|
      result = with_file_stub(:realpath, realpath_stub(@module_dir => '/real/mod', nodesets => resolved)) { write_nodeset }
      assert result[:ok], resolved
      assert_equal 'HOSTS: {}', File.read(File.join(nodesets, 'harness-multihost.yml'))
      FileUtils.rm_f(File.join(nodesets, 'harness-multihost.yml'))
    end
  end

  def test_stubbed_missing_parent_is_checked_via_nearest_existing_ancestor
    # spec/ exists (a planted link to elsewhere) but spec/acceptance/nodesets does not: the
    # check must run BEFORE mkdir_p creates anything under the link.
    spec_dir = File.join(@module_dir, 'spec')
    FileUtils.mkdir_p(spec_dir)
    result = with_file_stub(:realpath, realpath_stub(@module_dir => '/real/mod', spec_dir => '/elsewhere/spec')) { write_nodeset }

    refute result[:ok]
    refute Dir.exist?(File.join(spec_dir, 'acceptance')), 'must not create directories before the containment check'
  end

  def test_nodeset_is_created_exclusively_and_content_is_the_setfile
    result = write_nodeset
    assert result[:ok]
    assert_equal 'HOSTS: {}', File.read(File.join(@module_dir, ModuleTester::Adapters::HARNESS_NODESET))
    again = write_nodeset # now exists: refused, not overwritten
    refute again[:ok]
  end

  # ---- input validation before anything is provisioned ----

  def assert_rejected_before_provisioning(options, expect)
    svc = FakeProvisionService.new(hosts: created_hosts, stages: [])
    result = run_adapters(build({ vm_hosts: HOST_SPECS }.merge(options), provision_service: svc))
    assert_empty svc.provision_many_calls, 'nothing may be provisioned for an invalid config'
    assert_empty svc.torn_down
    assert_empty @vm.prepared
    assert_nil acceptance_call
    failed = result[:stages].find { |s| s.name == 'provision_vm' && s.status == 'failed' }
    refute_nil failed, 'expected a failed provision_vm stage'
    assert_includes failed.output, expect
  end

  def spec_with(index, **changes)
    HOST_SPECS.each_with_index.map { |s, i| i == index ? s.merge(changes.transform_keys(&:to_s)) : s.dup }
  end

  def test_host_name_with_newline_is_rejected
    assert_rejected_before_provisioning({ vm_hosts: spec_with(0, name: "nfs-server\n6.6.6.6 evil") }, 'invalid name')
  end

  def test_host_name_with_trailing_newline_is_rejected
    assert_rejected_before_provisioning({ vm_hosts: spec_with(0, name: "nfs-server\n") }, 'invalid name')
  end

  def test_host_name_with_path_traversal_is_rejected
    ['..', '../x', 'a/b', 'a..b', '.hidden'].each do |name|
      assert_rejected_before_provisioning({ vm_hosts: spec_with(0, name: name) }, 'invalid name')
    end
  end

  def test_uppercase_empty_and_overlong_host_names_are_rejected
    ['NFS-server', '', '1host', "a#{'b' * 63}", 'under_score', 'a b', nil, 5].each do |name|
      assert_rejected_before_provisioning({ vm_hosts: spec_with(0, name: name) }, 'invalid name')
    end
  end

  def test_longest_valid_host_name_is_accepted
    specs = spec_with(0, name: "a#{'b' * 62}")
    svc = FakeProvisionService.new(hosts: created_hosts, stages: [])
    run_adapters(build({ vm_hosts: specs }, provision_service: svc))
    refute_empty svc.provision_many_calls
  end

  def test_duplicate_host_names_are_rejected_with_a_clear_message
    assert_rejected_before_provisioning({ vm_hosts: spec_with(1, name: 'nfs-server') }, 'Duplicate host names: "nfs-server"')
  end

  def test_bad_roles_are_rejected
    [["default\nevil"], ['has space'], ['semi;colon'], [''], ['a/b'], [5], [], 'default', nil].each do |roles|
      assert_rejected_before_provisioning({ vm_hosts: spec_with(1, roles: roles) }, 'role')
    end
  end

  def test_bad_or_missing_image_is_rejected
    assert_rejected_before_provisioning({ vm_hosts: spec_with(1, image: '') }, 'image must be a non-empty string')
    assert_rejected_before_provisioning({ vm_hosts: spec_with(1, image: nil) }, 'image must be a non-empty string')
    assert_rejected_before_provisioning({ vm_hosts: spec_with(1, image: ['x']) }, 'image must be a non-empty string')
    assert_rejected_before_provisioning({ vm_hosts: spec_with(1, image: 'no-such-image') }, 'no-such-image')
  end

  def test_non_hash_host_spec_is_rejected
    specs = HOST_SPECS.map(&:dup)
    specs[1] = 'nfs-server2'
    assert_rejected_before_provisioning({ vm_hosts: specs }, 'is not an object')
    specs[1] = nil
    assert_rejected_before_provisioning({ vm_hosts: specs }, 'is not an object')
  end

  def test_leading_dash_rake_task_is_rejected
    ['-f evil.rb', '--trace', '-T'].each do |task|
      assert_rejected_before_provisioning({ acceptance_rake_task: task }, "must not start with '-'")
    end
  end

  def test_all_problems_are_reported_together
    specs = spec_with(0, name: 'BAD')
    specs[1] = 'nope'
    assert_rejected_before_provisioning({ vm_hosts: specs }, 'invalid name')
    assert_rejected_before_provisioning({ vm_hosts: specs }, 'is not an object')
  end

  def test_vm_hosts_that_is_not_an_array_is_rejected
    assert_rejected_before_provisioning({ vm_hosts: { 'name' => 'a' } }, 'must be an array')
  end

  # Ruby-side defense in depth: a name with a newline injects extra /etc/hosts
  # lines on every peer if it ever reaches the bash heredoc.
  def test_configure_peers_rejects_names_that_could_inject_hosts_lines
    stage = FakeStageRunner.new(internal_ips: { "a\n6.6.6.6 evil" => '10.0.0.9' })
    vm = ModuleTester::Vm.new(stage, @tmp)
    ents = [{ name: "a\n6.6.6.6 evil", roles: ['default'], host: host('34.0.0.1', 'u1'), key_path: '/k' }]
    stages, ok = vm.configure_peers(ents, @module_dir)
    refute ok
    assert_empty stage.calls, 'no ssh may run for an invalid name'
    assert_equal 'failed', stages.last.status
  end

  def test_write_multi_host_setfile_rejects_invalid_names
    vm = ModuleTester::Vm.new(FakeStageRunner.new, @tmp)
    ents = [{ name: '../x', roles: ['default'], host: host('34.0.0.1', 'u1'), key_path: '/k' }]
    assert_raises(ArgumentError) { vm.write_multi_host_setfile(ents, { '../x' => 'el-9-x86_64' }) }
  end

  def test_fewer_than_two_hosts_is_rejected_before_provisioning
    assert_rejected_before_provisioning({ vm_hosts: [HOST_SPECS[0]] }, 'at least 2 hosts are required, got 1')
  end

  def test_no_default_role_host_is_rejected_before_provisioning
    specs = HOST_SPECS.map { |s| s.merge('roles' => s['roles'] - ['default']) }
    specs.each { |s| s['roles'] = ['agent'] if s['roles'].empty? }
    assert_rejected_before_provisioning({ vm_hosts: specs }, "exactly one host must have the 'default' role, found 0")
  end

  def test_more_than_one_default_role_host_is_rejected_before_provisioning
    assert_rejected_before_provisioning({ vm_hosts: spec_with(2, roles: %w[default nfs_client]) },
                                        "exactly one host must have the 'default' role, found 2")
  end

  def test_exactly_one_default_role_host_among_two_is_accepted
    svc = FakeProvisionService.new(hosts: created_hosts(2), stages: [])
    run_adapters(build({ vm_hosts: HOST_SPECS.first(2) }, provision_service: svc))
    refute_empty svc.provision_many_calls
  end

  # ---- acceptance_rake_task leading '-' applies to every provisioner ----

  def assert_rake_task_rejected_before_anything_runs(result, stage_name, svc)
    assert_empty svc.provision_many_calls
    assert_empty svc.torn_down
    assert_nil acceptance_call
    assert_equal 0, result[:stages].count { |s| s.name.start_with?('teardown_vm') }
    failed = result[:stages].find { |s| s.name == stage_name && s.status == 'failed' }
    refute_nil failed, "expected a failed #{stage_name} stage"
    assert_includes failed.output, "must not start with '-'"
    assert_equal 'harness_error', ModuleTester::Classifier.resolve_state(result, { test_mode: 'acceptance' })
  end

  def test_leading_dash_rake_task_is_rejected_on_the_single_vm_gcp_path
    ['-f evil.rb', '--trace', '-T'].each do |task|
      svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
      provisioned_images = []
      svc.define_singleton_method(:provision) { |image, run_url:| provisioned_images << image; super(image, run_url: run_url) }
      result = run_adapters(single_vm(svc, acceptance_rake_task: task))
      assert_empty provisioned_images, 'single-VM path must not provision for an invalid task'
      assert_rake_task_rejected_before_anything_runs(result, 'provision_vm', svc)
    end
  end

  def test_leading_dash_rake_task_is_rejected_on_the_docker_path
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    adapters = build({ provisioner: 'docker', acceptance_rake_task: '--trace' }, provision_service: svc)
    built = []
    adapters.define_singleton_method(:prepare_docker_acceptance_env) { |env, _result, _profile| built << true; env.dup }
    result = run_adapters(adapters)
    assert_empty built, 'nothing may be built for an invalid task'
    assert_rake_task_rejected_before_anything_runs(result, 'build_sut_image', svc)
  end

  def test_valid_rake_task_and_no_task_are_unchanged_on_the_docker_path
    ['beaker:suites[default,x]', '', nil].each do |task|
      svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
      adapters = build({ provisioner: 'docker', acceptance_rake_task: task }, provision_service: svc)
      def adapters.prepare_docker_acceptance_env(env, _result, _profile) = env.dup
      run_adapters(adapters)
      expected = task.to_s.empty? ? 'beaker' : task
      assert_equal ['bundle', 'exec', 'rake', expected], acceptance_call[:command]
    end
  end

  # ---- single-VM path: platform lookup before provisioning, uuid recorded immediately ----

  def test_single_vm_unmapped_image_provisions_nothing
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    provisioned_images = []
    svc.define_singleton_method(:provision) { |image, run_url:| provisioned_images << image; super(image, run_url: run_url) }
    error = assert_raises(RuntimeError) { run_adapters(single_vm(svc, vm_image: 'no-such-image')) }
    assert_equal "No Beaker platform mapping for GCP image 'no-such-image' — add one to Vm::PLATFORM_BY_IMAGE", error.message
    assert_empty provisioned_images
    assert_empty svc.torn_down
  end

  def test_single_vm_interrupt_after_provision_still_tears_the_vm_down
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    adapters = single_vm(svc)
    fake_vm = adapters.instance_variable_get(:@vm)
    def fake_vm.prepare_vm(*) = raise(Interrupt)
    assert_raises(Interrupt) { run_adapters(adapters) }
    assert_equal ['uuid-1'], svc.torn_down
  end

  def test_single_vm_interrupt_during_install_still_tears_the_vm_down
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    adapters = single_vm(svc)
    fake_vm = adapters.instance_variable_get(:@vm)
    def fake_vm.install_puppet_core_vm(*) = raise(SignalException, 'TERM')
    assert_raises(SignalException) { run_adapters(adapters) }
    assert_equal ['uuid-1'], svc.torn_down
  end

  def test_single_vm_normal_path_tears_down_exactly_once_with_unchanged_stages
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    result = run_adapters(single_vm(svc))
    assert_equal ['uuid-1'], svc.torn_down
    assert_equal %w[rake_tasks provision_vm prepare_vm_verify_root install_puppet_core_vm acceptance_env acceptance_runtime_probe acceptance teardown_vm],
                 result[:stages].map(&:name)
  end
end

# ---- Failure diagnostics (docs/multi-host-acceptance-design.md §5.6) ----

# Vm whose ssh calls are scripted: `script.call(index, argv)` returns
# [output, exit_code, timed_out, seconds] (or raises); a fake clock advances by
# the returned seconds so the per-host budget is testable without sleeping.
class ScriptedDiagVm < ModuleTester::Vm
  attr_reader :argvs, :timeouts

  def initialize(workspace, &script)
    super(FakeStageRunner.new, workspace)
    @argvs = []
    @timeouts = []
    @now = 0.0
    @script = script || ->(index, _argv) { ["output #{index}\n", 0, false, 0.1] }
  end

  def run_diagnostic_command(argv, timeout)
    @argvs << argv
    @timeouts << timeout
    result = @script.call(@argvs.length - 1, argv)
    @now += result[3]
    result
  end

  private

  def monotonic_now
    @now
  end
end

class VmDiagnosticsTest < Minitest::Test
  include MultiHostHelpers

  def setup
    @saved_env = ENV.to_h
    ENV['PUPPET_CORE_API_KEY'] = 'k-sekret-api-key'
  end

  def teardown
    ENV.replace(@saved_env)
  end

  def diag(vm, name = 'nfs-server')
    result = nil
    capture_io { result = vm.collect_diagnostics(name, host('34.0.0.1', 'uuid-1'), '/keys/uuid-1_key') } # it also prints to the job log
    result
  end

  def test_runs_every_hardcoded_command_over_ssh_with_the_per_host_key_and_external_address
    vm = ScriptedDiagVm.new('/w')
    result = diag(vm)

    assert_equal 'diag_nfs-server', result.name
    assert_equal 'passed', result.status
    assert_equal ModuleTester::Vm::DIAG_COMMANDS.length, vm.argvs.length
    vm.argvs.zip(ModuleTester::Vm::DIAG_COMMANDS).each do |argv, (label, command)|
      assert_equal 'ssh', argv.first
      assert_includes argv, '-i'
      assert_equal '/keys/uuid-1_key', argv[argv.index('-i') + 1]
      assert_includes argv, 'root@34.0.0.1'
      assert_includes argv, 'BatchMode=yes'
      assert_equal "timeout #{ModuleTester::Vm::DIAG_REMOTE_TIMEOUT} bash -c #{Shellwords.escape(command)}", argv.last
      assert_includes result.output, "=== #{label} ==="
    end
    assert(vm.timeouts.all? { |t| t <= ModuleTester::Vm::DIAG_COMMAND_TIMEOUT })
  end

  def test_commands_are_read_only_constants
    joined = ModuleTester::Vm::DIAG_COMMANDS.map(&:last).join("\n")
    %w[systemctl\ --failed systemctl\ list-jobs journalctl exportfs\ -v firewall-cmd\ --list-all dmesg uptime].each { |c| assert_includes joined, c }
    refute_match(/\b(rm|reboot|restart|start|stop|kill|systemctl\s+(?:enable|disable|mask)|exportfs\s+-[ar]|setenforce|>>?)\b/, joined)
  end

  def test_output_is_redacted_for_the_litmus_password_and_api_key
    vm = ScriptedDiagVm.new('/w') { |_i, _argv| ["pw S3cretLitmusPw key k-sekret-api-key forge-key:abc123 ok\n", 0, false, 0.1] }
    result = diag(vm)

    refute_includes result.output, 'S3cretLitmusPw'
    refute_includes result.output, 'k-sekret-api-key'
    refute_includes result.output, 'abc123'
    assert_includes result.output, '[REDACTED]'
  end

  def test_each_command_output_is_capped_to_the_tail
    limit = ModuleTester::Vm::DIAG_OUTPUT_LIMIT
    big = ('x' * (limit * 2)) + 'THE-END'
    vm = ScriptedDiagVm.new('/w') { |_i, _argv| [big, 0, false, 0.1] }
    result = diag(vm)

    assert_includes result.output, 'THE-END'
    assert_includes result.output, "truncated to the last #{limit} bytes"
    assert_operator result.output.bytesize, :<, (limit + 500) * ModuleTester::Vm::DIAG_COMMANDS.length
  end

  def test_unreachable_host_fails_fast_after_the_first_command
    [[nil, 255, false, 10.0], ['', nil, true, 25.0]].each do |first|
      vm = ScriptedDiagVm.new('/w') { |_i, _argv| first }
      result = diag(vm)

      assert_equal 1, vm.argvs.length, 'a dead host must not burn its budget on every command'
      assert_equal 'failed', result.status
      assert_includes result.output, 'unreachable'
    end
  end

  def test_hung_commands_cannot_exceed_the_per_host_budget
    # Every command "takes" its full hard limit; the budget must cut the host off.
    vm = ScriptedDiagVm.new('/w') { |i, _argv| i.zero? ? ['up', 0, false, 0.1] : ['', nil, true, 25.0] }
    result = diag(vm)

    assert_equal 'passed', result.status
    assert_operator result.duration_seconds, :<=, ModuleTester::Vm::DIAG_HOST_BUDGET + ModuleTester::Vm::DIAG_COMMAND_TIMEOUT
    assert_operator vm.argvs.length, :<, ModuleTester::Vm::DIAG_COMMANDS.length
    assert_includes result.output, 'budget exhausted'
    assert_includes result.output, 'TIMEOUT'
    assert(vm.timeouts.each_with_index.all? { |t, i| t <= ModuleTester::Vm::DIAG_COMMAND_TIMEOUT && (i.zero? || t >= 1) })
  end

  def test_one_command_raising_does_not_stop_the_rest
    vm = ScriptedDiagVm.new('/w') { |i, _argv| i == 2 ? raise('ssh blew up') : ["ok #{i}", 0, false, 0.1] }
    result = diag(vm)

    assert_equal ModuleTester::Vm::DIAG_COMMANDS.length, vm.argvs.length
    assert_includes result.output, 'raised RuntimeError: ssh blew up'
    assert_equal 'passed', result.status
  end

  def test_invalid_host_name_is_refused_before_any_ssh
    vm = ScriptedDiagVm.new('/w')
    assert_raises(ArgumentError) { diag(vm, "a\nb") }
    assert_empty vm.argvs
  end

  # ---- the real bounded runner (a local ruby child stands in for ssh) ----

  def real_vm
    ModuleTester::Vm.new(FakeStageRunner.new, '/w')
  end

  def test_runner_returns_output_and_exit_code
    out, code, timed_out, = real_vm.run_diagnostic_command([RbConfig.ruby, '-e', 'puts "hello"; exit 3'], 20)
    assert_equal 3, code
    refute timed_out
    assert_includes out, 'hello'
  end

  def test_runner_kills_a_hung_child_at_the_deadline_and_keeps_partial_output
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    out, code, timed_out, = real_vm.run_diagnostic_command([RbConfig.ruby, '-e', '$stdout.sync = true; puts "partial"; sleep 60'], 1)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert timed_out
    assert_nil code
    assert_includes out, 'partial'
    assert_operator elapsed, :<, 15
  end

  def test_runner_bounds_memory_to_the_tail_of_a_huge_output
    limit = ModuleTester::Vm::DIAG_OUTPUT_LIMIT
    out, code, = real_vm.run_diagnostic_command([RbConfig.ruby, '-e', "print 'a' * #{limit * 6}; print 'TAIL'"], 30)
    assert_equal 0, code
    assert_operator out.bytesize, :<=, (limit * 2) + 100
    assert out.end_with?('TAIL')
    assert_includes out, 'earlier bytes dropped'
  end
end

# Diagnostics wiring in Adapters#run_acceptance: when, for whom, in what order.
class AdaptersDiagnosticsTest < AdaptersAcceptanceTest
  undef_method(*AdaptersAcceptanceTest.public_instance_methods(false).grep(/\Atest_/))

  # Records the order of diagnostics and teardown; per-host behaviour is scripted.
  class DiagVm < FakeVm
    attr_reader :diag_calls

    def initialize(stage, workspace, events:, behaviour: {})
      super(stage, workspace)
      @events = events
      @behaviour = behaviour
      @diag_calls = []
    end

    def collect_diagnostics(name, host, key_path, **)
      @events << "diag:#{name}"
      @diag_calls << { name: name, ip: host.ip, key_path: key_path }
      case (action = @behaviour[name])
      when :raise then raise "diag boom on #{name}"
      when :interrupt then raise Interrupt
      when :unreachable
        ModuleTester::StageResult.new(name: "diag_#{name}", status: 'failed', command: '', exit_code: 1, duration_seconds: 0, output: 'unreachable')
      else
        _ = action
        ModuleTester::StageResult.new(name: "diag_#{name}", status: 'passed', command: '', exit_code: 0, duration_seconds: 0, output: "uptime of #{name}")
      end
    end
  end

  def setup
    super
    @events = []
  end

  def diag_run(acceptance: :fail, behaviour: {})
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    events = @events
    svc.define_singleton_method(:teardown) { |uuid| events << "teardown:#{uuid}"; super(uuid) }
    @diag_vm = DiagVm.new(FakeStageRunner.new(internal_ips: PEER_IPS), @tmp, events: events, behaviour: behaviour)
    adapters = build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: @diag_vm)
    case acceptance
    when :fail then @stage.instance_variable_set(:@fail, ['acceptance'])
    when :timeout
      @stage.define_singleton_method(:run_stage) do |name, command, *rest, **kw|
        next super(name, command, *rest, **kw) unless name == 'acceptance'

        ModuleTester::StageResult.new(name: name, status: 'failed', command: command.join(' '), exit_code: -1,
                                      duration_seconds: 5405, output: 'Timeout after 5400s')
      end
    end
    @svc = svc
    run_adapters(adapters)
  end

  def classify(result)
    ModuleTester::Classifier.resolve_state(result, { test_mode: 'acceptance' })
  end

  def test_not_run_when_acceptance_passes
    result = diag_run(acceptance: :pass)

    assert_empty @diag_vm.diag_calls
    assert(result[:stages].none? { |s| s.name.start_with?('diag_') })
    assert_equal 'compatible', classify(result)
    assert_equal %w[teardown:uuid-1 teardown:uuid-2 teardown:uuid-3], @events
  end

  def test_runs_per_host_after_a_failed_acceptance_and_before_teardown
    result = diag_run

    assert_equal %w[nfs-server nfs-server2 nfs-client], @diag_vm.diag_calls.map { |c| c[:name] }
    assert_equal %w[34.0.0.1 34.0.0.2 34.0.0.3], @diag_vm.diag_calls.map { |c| c[:ip] }
    assert(@diag_vm.diag_calls.all? { |c| c[:key_path].end_with?('_key') })
    assert_equal %w[diag:nfs-server diag:nfs-server2 diag:nfs-client teardown:uuid-1 teardown:uuid-2 teardown:uuid-3], @events

    names = result[:stages].map(&:name)
    assert_equal %w[acceptance diag_nfs-server diag_nfs-server2 diag_nfs-client teardown_vm teardown_vm teardown_vm], names.drop_while { |n| n != 'acceptance' }
    assert_equal 'not_compatible', classify(result)
  end

  def test_runs_after_an_acceptance_timeout_too
    result = diag_run(acceptance: :timeout)

    assert_equal 3, @diag_vm.diag_calls.length
    assert_equal %w[uuid-1 uuid-2 uuid-3], @svc.torn_down
    assert_equal 'not_compatible', classify(result)
  end

  def test_one_hosts_failure_or_raise_does_not_block_the_others_or_teardown
    result = diag_run(behaviour: { 'nfs-server' => :raise, 'nfs-server2' => :unreachable })

    assert_equal 3, @diag_vm.diag_calls.length
    by_name = result[:stages].select { |s| s.name.start_with?('diag_') }.to_h { |s| [s.name, s] }
    assert_equal 'failed', by_name['diag_nfs-server'].status
    assert_includes by_name['diag_nfs-server'].output, 'diag boom on nfs-server'
    assert_equal 'failed', by_name['diag_nfs-server2'].status
    assert_equal 'passed', by_name['diag_nfs-client'].status
    assert_equal %w[uuid-1 uuid-2 uuid-3], @svc.torn_down
    assert_equal 'not_compatible', classify(result), 'failed diagnostics must not turn a module failure into harness_error'
  end

  def test_interrupt_during_diagnostics_still_tears_everything_down
    hosts, stages = provisioned
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    vm = DiagVm.new(FakeStageRunner.new(internal_ips: PEER_IPS), @tmp, events: @events, behaviour: { 'nfs-server2' => :interrupt })
    adapters = build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: vm)
    @stage.instance_variable_set(:@fail, ['acceptance'])

    assert_raises(Interrupt) { run_adapters(adapters) }
    assert_equal %w[uuid-1 uuid-2 uuid-3], svc.torn_down
  end

  def test_single_vm_failure_collects_one_diag_vm_stage_before_teardown
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    events = @events
    svc.define_singleton_method(:teardown) { |uuid| events << "teardown:#{uuid}"; super(uuid) }
    adapters = single_vm(svc)
    adapters.instance_variable_get(:@stage).instance_variable_set(:@fail, ['acceptance'])
    adapters.instance_variable_get(:@vm).define_singleton_method(:collect_diagnostics) do |name, *_rest, **|
      events << "diag:#{name}"
      ModuleTester::StageResult.new(name: "diag_#{name}", status: 'passed', command: '', exit_code: 0, duration_seconds: 0, output: 'ok')
    end
    result = run_adapters(adapters)

    assert_equal %w[diag:vm teardown:uuid-1], @events
    assert_equal 1, result[:stages].count { |s| s.name == 'diag_vm' }
    assert_equal 'not_compatible', classify(result)
  end

  def test_single_vm_success_stage_list_is_unchanged_and_has_no_diagnostics
    svc = FakeProvisionService.new(hosts: created_hosts(1), stages: [])
    result = run_adapters(single_vm(svc))
    assert_equal %w[rake_tasks provision_vm prepare_vm_verify_root install_puppet_core_vm acceptance_env acceptance_runtime_probe acceptance teardown_vm],
                 result[:stages].map(&:name)
  end

  def test_failures_before_acceptance_never_run_diagnostics
    hosts, = provisioned(2)
    stages = [stage('provision_vm_nfs-server'), stage('provision_vm_nfs-server2'), stage('provision_vm_nfs-client', 'failed', 'HTTP 500')]
    svc = FakeProvisionService.new(hosts: hosts, stages: stages)
    vm = DiagVm.new(FakeStageRunner.new, @tmp, events: @events)
    run_adapters(build({ vm_hosts: HOST_SPECS }, provision_service: svc, vm: vm))

    assert_empty vm.diag_calls
  end
end

# Diagnostic stages are evidence only: whatever their status, they never change the verdict.
class ClassifierDiagnosticsTest < Minitest::Test
  include MultiHostHelpers

  def state(*stages)
    ModuleTester::Classifier.resolve_state({ auth_status: 'ok', stages: stages }, { test_mode: 'acceptance' })
  end

  def test_diag_stage_names_are_not_harness_stages
    %w[diag_nfs-server diag_vm diag_provision-vm diag_collect].each do |name|
      refute ModuleTester::Classifier.per_host_harness_stage?(name), name
    end
  end

  def test_failed_or_passed_diag_stages_do_not_change_a_module_failure
    failed = [stage('acceptance', 'failed', 'spec failure')]
    assert_equal 'not_compatible', state(*failed)
    assert_equal 'not_compatible', state(*failed, stage('diag_nfs-server', 'failed', 'unreachable'), stage('diag_nfs-client'))
    assert_equal 'not_compatible', state(*failed, stage('diag_nfs-server'), stage('diag_nfs-client'))
  end

  def test_diag_stages_do_not_change_a_pass_or_an_inconclusive_run
    assert_equal 'compatible', state(stage('acceptance'), stage('diag_nfs-server', 'failed', 'x'))
    assert_equal 'inconclusive', state(stage('diag_nfs-server', 'failed', 'x'))
  end

  def test_diag_stages_do_not_mask_a_real_harness_error
    assert_equal 'harness_error', state(stage('provision_vm_a', 'failed'), stage('acceptance', 'failed', 'x'), stage('diag_a'))
  end
end
