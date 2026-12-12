require "test_helper"

# The AI settings pages show what the AI configuration holds (Ai::Config and its tables), never
# what this web process's ENV or the old Setting fields say: those reach the tables only through an
# AI worker's load.
class AiSettingsViewsTest < ActiveSupport::TestCase
  OLD_SETTINGS = /Setting\.(openai|anthropic|jev|llm|external_assistant|categorization_provider)_/

  test "no AI settings view or controller reads ENV or the old AI settings" do
    files = Rails.root.glob("app/{views,controllers,helpers}/settings/ai/**/*.{erb,rb}")
    assert files.any?

    files.each do |file|
      text = file.readlines.reject { _1.lstrip.start_with?("#", "<%#") }.join
      assert_no_match(/\bENV(\[|\.)/, text, "#{file.relative_path_from(Rails.root)} reads ENV")
      assert_no_match(OLD_SETTINGS, text, "#{file.relative_path_from(Rails.root)} reads an old AI setting")
      assert_no_match(/LegacyEnvConfig/, text, "#{file.relative_path_from(Rails.root)} reads the deprecated ENV path")
    end
  end
end
