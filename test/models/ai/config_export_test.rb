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

  test "two endpoints whose secrets would share a variable are refused" do
    endpoints = %w[team-a team_a].map { ai_endpoint(name: _1, base_url: "https://#{_1}.example.test/v1", api_key: "key-#{_1}") }
    config = Ai::Config.new(endpoints:)

    error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigExport.call(config) }
    assert_match "${AI_KEY_TEAM_A}", error.message
  end

  test "the secrets go to an env file only its owner can read, which loads the export back" do
    yaml, secrets = Ai::ConfigExport.call
    Dir.mktmpdir do |dir|
      path = Ai::ConfigExport.write_secrets(secrets, File.join(dir, "secrets.env"))

      assert_equal "600", format("%o", File.stat(path).mode & 0o777)
      written = Dotenv.parse(path)
      assert_equal secrets, written
      File.write(File.join(dir, "ai.yml"), yaml)
      with_env_overrides(written) do
        assert_equal Ai::Config::Structure.from_config(Ai::Config.from_tables),
                     Ai::Config::Structure.canonical(Ai::ConfigFile.parse(File.join(dir, "ai.yml")))
      end
    end
  end

  test "a secret with a line break is refused rather than written broken" do
    error = assert_raises(Ai::Config::Structure::Invalid) do
      Ai::ConfigExport.write_secrets({ "AI_KEY_X" => "a\nb" }, File::NULL)
    end
    assert_match "AI_KEY_X", error.message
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
