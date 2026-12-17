# frozen_string_literal: true

# Run with: ruby tests/test_ruby_version_report.rb  (stdlib minitest only)
require 'minitest/autorun'
require 'tmpdir'
require 'json'
require_relative '../lib/module_tester/result'
require_relative '../lib/module_tester/reporting'

class RubyVersionReportTest < Minitest::Test
  def with_source_env(value)
    old = ENV['RUNNER_RUBY_VERSION_SOURCE']
    value.nil? ? ENV.delete('RUNNER_RUBY_VERSION_SOURCE') : ENV['RUNNER_RUBY_VERSION_SOURCE'] = value
    yield
  ensure
    old.nil? ? ENV.delete('RUNNER_RUBY_VERSION_SOURCE') : ENV['RUNNER_RUBY_VERSION_SOURCE'] = old
  end

  def built(source_env)
    with_source_env(source_env) { ModuleTester::Result.build('mod', 'main', '8-latest-maintained', 'unit') }
  end

  def report_entry(result)
    Dir.mktmpdir do |dir|
      ModuleTester::Reporting.new(dir).write_reports([result])
      JSON.parse(File.read(File.join(dir, 'compatibility-report.json')))['results'].first
    end
  end

  def test_build_records_running_ruby
    assert_equal RUBY_VERSION, built(nil)[:ruby_version]
  end

  def test_source_module
    assert_equal 'module', built('module')[:ruby_version_source]
    assert_equal 'module', built(" module\n")[:ruby_version_source]
  end

  def test_source_profile
    assert_equal 'profile', built('profile')[:ruby_version_source]
  end

  def test_source_defaults_to_profile_when_unset_or_empty
    assert_equal 'profile', built(nil)[:ruby_version_source]
    assert_equal 'profile', built('')[:ruby_version_source]
  end

  def test_source_unrecognised_value_falls_back_to_profile
    assert_equal 'profile', built('Module')[:ruby_version_source]
    assert_equal 'profile', built('bogus')[:ruby_version_source]
  end

  def test_report_json_includes_fields
    entry = report_entry(built('module'))
    assert_equal RUBY_VERSION, entry['ruby_version']
    assert_equal 'module', entry['ruby_version_source']
    entry = report_entry(built(nil))
    assert_equal 'profile', entry['ruby_version_source']
  end
end
