require "test_helper"

class Family::AiSettingsTest < ActiveSupport::TestCase
  setup { @family = families(:dylan_family) }

  test "chat mode is external only for an external assistant type" do
    @family.update!(assistant_type: "external")
    assert @family.chat_mode_external?

    @family.update!(assistant_type: "builtin")
    assert_not @family.chat_mode_external?
  end

  test "the settings' constants and validations are still Family's" do
    assert_equal %w[builtin external], Family::ASSISTANT_TYPES

    @family.categorization_confidence_threshold = 2
    assert_not @family.valid?
    assert @family.errors.key?(:categorization_confidence_threshold)
  end
end
