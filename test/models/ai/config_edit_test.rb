require "test_helper"

class Ai::ConfigEditTest < ActiveSupport::TestCase
  test "a page write saves the rows and refreshes the digest from the tables" do
    Ai::ConfigEdit.call { ai_endpoints(:gpu).update!(timeout_seconds: 120) }

    assert_equal Ai::Config::Structure.digest(Ai::Config::Structure.from_config(Ai::Config.from_tables)), Setting.ai_config_digest
    assert_equal 120, Ai::Config.from_tables.endpoint("gpu").timeout_seconds
  end

  test "under another source a page write is refused and saves nothing" do
    %w[config_file legacy_env].each do |source|
      Setting.ai_config_source = source

      assert_raises(Ai::ConfigEdit::NotEditable) { Ai::ConfigEdit.call { ai_endpoints(:gpu).update!(timeout_seconds: 5) } }
      assert_equal 60, ai_endpoints(:gpu).reload.timeout_seconds
    end
  ensure
    Setting.ai_config_source = "ui"
  end

  test "with deprecated variables that couldn't be loaded, a page write is refused" do
    Setting.ai_legacy_env_variables = %w[OPENAI_ACCESS_TOKEN]

    assert_not Ai::ConfigEdit.editable?
    assert_equal :legacy_env, Ai::Config.from_tables.source.to_sym
    assert_raises(Ai::ConfigEdit::NotEditable) { Ai::ConfigEdit.call { ai_endpoints(:gpu).update!(timeout_seconds: 5) } }
  ensure
    Setting.ai_legacy_env_variables = []
  end

  test "a change that would break the configuration is rolled back" do
    second = AiModel.create!(ai_endpoint: ai_endpoints(:embed), name: "bge-m3", capabilities: %w[embedding])

    assert_raises(Ai::Config::Structure::Invalid, ActiveRecord::RecordInvalid) do
      Ai::ConfigEdit.call { AiRoute.new(feature: "embed", position: 1, ai_model: second).save!(validate: false) }
    end
    assert_equal 1, AiRoute.where(feature: "embed").count
  end

  test "adopt keeps the rows and makes them the UI's" do
    Setting.ai_config_source = "config_file"
    before = Ai::Config::Structure.from_config(Ai::Config.from_tables)

    Ai::ConfigLoader.adopt!

    assert_equal "ui", Setting.stored(:ai_config_source)
    assert_equal before, Ai::Config::Structure.from_config(Ai::Config.from_tables)
  ensure
    Setting.ai_config_source = "ui"
  end
end
