# frozen_string_literal: true

# Run with: ruby tests/test_strip_secrets.rb  (stdlib minitest only, no bundle needed)
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require_relative '../lib/module_tester/docker'

class StripSecretsTest < Minitest::Test
  KEYS = %w[PUPPET_CORE_API_KEY PASSWORD USERNAME BUNDLE_RUBYGEMS___PUPPETCORE__PUPPET__COM].freeze

  def setup
    @saved = KEYS.to_h { |k| [k, ENV.fetch(k, nil)] }
    KEYS.each { |k| ENV[k] = "value-of-#{k}" }
  end

  def teardown
    @saved.each { |k, v| ENV[k] = v }
  end

  # Child process reports which of the secret variables it can see.
  def visible_secrets(env)
    script = "puts #{KEYS.inspect}.select { |k| ENV.key?(k) }.join(',')"
    out, status = Open3.capture2e(env, RbConfig.ruby, '-e', script)
    assert status.success?, out
    out.strip.split(',')
  end

  def test_child_inherits_secrets_without_stripping
    assert_equal KEYS.sort, visible_secrets(ENV.to_h).sort
  end

  def test_stripped_env_hides_secrets_from_child_process
    env = ENV.to_h
    ModuleTester::Docker.strip_secrets_from_env!(env)
    assert_empty visible_secrets(env)
  end

  def test_strip_leaves_other_variables_alone
    env = ENV.to_h.merge('HARNESS_KEEP_ME' => 'yes')
    ModuleTester::Docker.strip_secrets_from_env!(env)
    assert_equal 'yes', env['HARNESS_KEEP_ME']
  end
end
