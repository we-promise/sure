require "test_helper"

class Ai::ConfigExportTest < ActiveSupport::TestCase
  include AiTestHelper
  include AiLegacySetups

  test "the export loads back to the configuration it came from, keys from the variables it lists" do
    in_ai_setup("M2", family: families(:dylan_family)) do
      with_env_overrides("OPENAI_EXTRA_HEADERS" => '{"cf-aig-authorization":"Bearer abc","x-session":"{session_id}"}') do
        Ai::ConfigLoader.load!(Ai::LegacyEnvConfig.structure, source: :legacy_env)
        yaml, secrets = Ai::ConfigExport.call

        assert_not_includes yaml, "sk-test"
        assert_not_includes yaml, "Bearer abc"
        assert_includes yaml, "{session_id}"
        secrets.each_key { assert_includes yaml, "${#{_1}}" }

        file = Tempfile.new([ "ai", ".yml" ]).tap { _1.write(yaml) && _1.close }
        with_env_overrides(secrets) do
          assert_equal Setting.ai_config_digest, Ai::Config::Structure.digest(Ai::ConfigFile.parse(file.path))
        end
      ensure
        file&.unlink
      end
    end
  end

  test "the fixtures export and load back unchanged" do
    yaml, secrets = Ai::ConfigExport.call
    file = Tempfile.new([ "ai", ".yml" ]).tap { _1.write(yaml) && _1.close }

    with_env_overrides(secrets) do
      assert_equal Ai::Config::Structure.from_config(Ai::Config.from_tables),
                   Ai::Config::Structure.canonical(Ai::ConfigFile.parse(file.path))
    end
  ensure
    file&.unlink
  end
end
