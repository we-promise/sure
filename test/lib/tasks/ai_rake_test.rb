require "test_helper"

RakeTaskTestHelper.load_task("ai:installed_config", "ai")

class AiRakeTest < ActiveSupport::TestCase
  setup do
    RakeTaskTestHelper.prepare("ai:installed_config")
  end

  test "an eval uses the configuration the AI workers installed, and loads one only into a database that never had one" do
    Ai::ConfigLoader.load!({ "endpoints" => [ { "name" => "gpu", "protocol" => "compatible", "base_url" => "http://llm:8080/v1", "location" => "local" } ] },
                           source: :config_file)
    Ai::ConfigFile.expects(:boot!).never
    Rake::Task["ai:installed_config"].invoke
    assert_equal :config_file, Ai::Config.current.source

    Ai::ConfigLoader.load!({}, source: :config_file)
    assert_not AiEndpoint.exists?
    Rake::Task["ai:installed_config"].reenable
    Rake::Task["ai:installed_config"].invoke
    assert_equal :config_file, Ai::Config.current.source, "an installed configuration without endpoints is still the workers'"

    Setting.where(var: %w[ai_config_digest ai_config_source]).delete_all
    Ai::ConfigFile.unstub(:boot!)
    Ai::ConfigFile.expects(:boot!).once
    Rake::Task["ai:installed_config"].reenable
    Rake::Task["ai:installed_config"].invoke
  end
end
