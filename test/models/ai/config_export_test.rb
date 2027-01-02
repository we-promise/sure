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

  test "a key and header with quotes and backslashes come back byte for byte through the export and its env file" do
    key, header = %q(sk-"quoted"\path\n), %q(Bearer a\"b c#d $x)
    endpoint = ai_endpoint(name: "gw", base_url: "https://gw.example.test/v1", api_key: key, extra_headers: { "X-Auth" => header })
    yaml, secrets = Ai::ConfigExport.call(Ai::Config.new(endpoints: [ endpoint ]))

    Dir.mktmpdir do |dir|
      written = Dotenv.parse(Ai::ConfigExport.write_secrets(secrets, File.join(dir, "secrets.env")))
      File.write(File.join(dir, "ai.yml"), yaml)
      parsed = with_env_overrides(written) { Ai::ConfigFile.parse(File.join(dir, "ai.yml")) }["endpoints"].sole

      assert_equal [ key, header ], [ parsed["api_key"], parsed["extra_headers"]["X-Auth"] ]
    end
  end

  test "a URL with a password and a header with a secret around {session_id} go to variables, and load back" do
    url, header = "https://alice:pw-123@gw.example.test/v1", "secret-token; session={session_id}"
    endpoint = ai_endpoint(name: "gw", base_url: url, extra_headers: { "X-Auth" => header, "X-Session" => "{session_id}" })
    yaml, secrets = Ai::ConfigExport.call(Ai::Config.new(endpoints: [ endpoint ]))

    assert_not_includes yaml, "pw-123"
    assert_not_includes yaml, "secret-token"
    assert_includes yaml, "X-Session: \"{session_id}\""
    assert_equal({ "AI_KEY_GW" => "test-key", "AI_URL_GW" => url, "AI_HEADER_GW_X_AUTH" => header }, secrets)
    parsed = with_env_overrides(secrets) { Ai::ConfigFile.parse(Tempfile.new([ "ai", ".yml" ]).tap { _1.write(yaml) && _1.close }.path) }
    assert_equal [ url, header ], [ parsed["endpoints"].sole["base_url"], parsed["endpoints"].sole["extra_headers"]["X-Auth"] ]
  end

  test "the same header in both sets goes to a variable each" do
    endpoint = ai_endpoint(name: "gw", extra_headers: { "X-Org" => "all" }, server_key_headers: { "X-Org" => "server" })
    _, secrets = Ai::ConfigExport.call(Ai::Config.new(endpoints: [ endpoint ]))

    assert_equal({ "AI_HEADER_GW_X_ORG" => "all", "AI_SERVER_KEY_HEADER_GW_X_ORG" => "server" }, secrets.except("AI_KEY_GW"))
  end

  test "a URL with a query goes to a variable, and a blank header stays in the file, and both load back" do
    url = "https://gw.example.test/v1?key=q-secret"
    endpoint = ai_endpoint(name: "gw", base_url: url, extra_headers: { "X-Optional" => "" })
    yaml, secrets = Ai::ConfigExport.call(Ai::Config.new(endpoints: [ endpoint ]))

    assert_not_includes yaml, "q-secret"
    assert_equal({ "AI_KEY_GW" => "test-key", "AI_URL_GW" => url }, secrets)
    parsed = with_env_overrides(secrets) { Ai::ConfigFile.parse(Tempfile.new([ "ai", ".yml" ]).tap { _1.write(yaml) && _1.close }.path) }
    assert_equal [ url, "" ], [ parsed["endpoints"].sole["base_url"], parsed["endpoints"].sole["extra_headers"]["X-Optional"] ]
  end

  test "an API key goes to a variable even when it reads {session_id}" do
    endpoint = ai_endpoint(name: "gw", base_url: "https://gw.example.test/v1", api_key: "{session_id}")
    yaml, secrets = Ai::ConfigExport.call(Ai::Config.new(endpoints: [ endpoint ]))

    assert_not_includes yaml, "{session_id}"
    assert_equal({ "AI_KEY_GW" => "{session_id}" }, secrets)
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

  test "a secret's dollar signs, hashes and spaces survive the env file; a line break or single quote is refused" do
    secrets = { "AI_KEY_X" => " p$w#rd\\x ", "AI_KEY_Y" => "${HOME}" }
    Dir.mktmpdir do |dir|
      assert_equal secrets, Dotenv.parse(Ai::ConfigExport.write_secrets(secrets, File.join(dir, "secrets.env")))
    end

    [ "a\nb", "it's" ].each do |value|
      error = assert_raises(Ai::Config::Structure::Invalid) { Ai::ConfigExport.write_secrets({ "AI_KEY_X" => value }, File::NULL) }
      assert_match "AI_KEY_X", error.message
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
