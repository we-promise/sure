require "test_helper"
require "puma/configuration"

class PumaConfigTest < ActiveSupport::TestCase
  test "WEB_CONCURRENCY=1 runs a single process, not a one-worker cluster" do
    assert_equal 0, production_config("WEB_CONCURRENCY" => "1").options[:workers]
  end

  test "an unset WEB_CONCURRENCY runs a single process" do
    assert_equal 0, production_config("WEB_CONCURRENCY" => nil).options[:workers]
  end

  test "WEB_CONCURRENCY above 1 runs that many workers" do
    assert_equal 3, production_config("WEB_CONCURRENCY" => "3").options[:workers]
  end

  test "SIDEKIQ_EMBEDDED stops Puma before it forks cluster workers" do
    hooks = production_config("SIDEKIQ_EMBEDDED" => "true").options.all_of(:before_fork)
    assert_equal 1, hooks.size

    error = assert_raises(SystemExit) { capture_io { hooks.first[:block].call(nil) } }
    assert_not error.success?
  end

  test "the stop says what to change" do
    hook = production_config("SIDEKIQ_EMBEDDED" => "true").options.all_of(:before_fork).first
    _, err = capture_io { assert_raises(SystemExit) { hook[:block].call(nil) } }
    assert_match "needs single mode", err
    assert_match "WEB_CONCURRENCY", err
  end

  test "without SIDEKIQ_EMBEDDED nothing stops a cluster" do
    assert_empty production_config("WEB_CONCURRENCY" => "3").options.all_of(:before_fork)
  end

  private
    def production_config(env)
      with_env_overrides(env.reverse_merge("RAILS_ENV" => "production", "SIDEKIQ_EMBEDDED" => nil)) do
        config = Puma::Configuration.new({ config_files: [ Rails.root.join("config/puma.rb").to_s ] }, {}, ENV.to_h)
        config.clamp
        config
      end
    end
end
