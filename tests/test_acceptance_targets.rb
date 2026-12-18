# frozen_string_literal: true

# Run with: ruby -Ilib tests/test_acceptance_targets.rb  (stdlib minitest only)
require 'minitest/autorun'
require 'json'
require 'yaml'
require_relative '../lib/module_tester/vm'

class AcceptanceTargetsTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SETFILE_DIR = File.join(ROOT, 'config', 'beaker', 'setfiles')

  def targets
    mods = JSON.parse(File.read(File.join(ROOT, 'config', 'modules.json')))['modules']
    mods.flat_map do |m|
      ((m['acceptance'] || {})['targets'] || []).map { |t| [m['repo'], t] }
    end
  end

  def test_docker_targets_reference_existing_setfiles
    checked = 0
    targets.each do |repo, t|
      next if t['provisioner'] == 'gcp'

      checked += 1
      path = File.join(SETFILE_DIR, "#{t['setfile']}.yml")
      assert File.file?(path), "#{repo} target #{t['name']}: setfile '#{t['setfile']}' missing under config/beaker/setfiles/"
    end
    assert_operator checked, :>, 0
  end

  def test_gcp_targets_have_platform_mapping
    checked = 0
    targets.each do |repo, t|
      next unless t['provisioner'] == 'gcp'

      checked += 1
      # A multi-host target (docs/multi-host-acceptance-design.md) declares
      # `hosts[]` with a per-host image instead of a single `image`.
      images = t['hosts'] ? t['hosts'].map { |h| h['image'] } : [t['image']]
      images.each do |image|
        assert ModuleTester::Vm::PLATFORM_BY_IMAGE.key?(image),
               "#{repo} target #{t['name']}: image '#{image}' not in Vm::PLATFORM_BY_IMAGE"
      end
    end
    assert_operator checked, :>, 0
  end

  def test_debian13_platform_mapping
    assert_equal 'debian-13-x86_64', ModuleTester::Vm.platform_for_image('debian-13')
  end

  def test_unknown_image_raises
    assert_raises(RuntimeError) { ModuleTester::Vm.platform_for_image('no-such-image') }
  end

  def test_debian13_setfile_is_debian13
    cfg = YAML.load_file(File.join(SETFILE_DIR, 'debian13-systemd.yml'))
    hosts = cfg['HOSTS'].values
    assert(hosts.all? { |h| h['platform'] == 'debian-13-x86_64' && h['image'] == 'debian:13' })
  end

  def test_no_debian12_references_remain_in_targets
    refs = targets.select { |_, t| [t['setfile'], t['image'], *(t['hosts'] || []).map { |h| h['image'] }].compact.any? { |v| v.include?('debian12') || v == 'debian-12' } }
    assert_empty refs.map { |r, t| "#{r}:#{t['name']}" }
  end
end
