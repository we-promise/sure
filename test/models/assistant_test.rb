require "test_helper"

class AssistantTest < ActiveSupport::TestCase
  test "default registry includes the analytical read tools and gates preview reads" do
    default_classes = Assistant.function_classes

    assert_includes default_classes, Assistant::Function::GetMerchants
    assert_includes default_classes, Assistant::Function::GetRecurringTransactions
    assert_not_includes default_classes, Assistant::Function::GetInsights
    assert_not_includes default_classes, Assistant::Function::GetValuations

    preview_user = users(:family_admin)
    preview_user.update!(preferences: (preview_user.preferences || {}).merge("preview_features_enabled" => true))
    preview_classes = Assistant.function_classes(preview_user)

    assert_includes preview_classes, Assistant::Function::GetInsights
    assert_includes preview_classes, Assistant::Function::GetValuations
  end

  test "guest registry leaves out the tools that change categories and tags" do
    guest_classes = Assistant.function_classes(family_guest)
    # With preview features on, so a preview-gated tool in the list is offered
    # to the member and the comparison is about the guest rule alone.
    member = users(:family_admin)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    member_classes = Assistant.function_classes(member)

    Assistant::FAMILY_CONFIG_FUNCTION_CLASSES.each do |fn_class|
      assert_not_includes guest_classes, fn_class
      assert_includes member_classes, fn_class
    end
    assert_includes guest_classes, Assistant::Function::GetCategories
  end

  test "guest registry leaves out the rule write tools" do
    guest_classes = Assistant.function_classes(family_guest)
    admin_classes = Assistant.function_classes(users(:family_admin))

    [
      Assistant::Function::CreateRule,
      Assistant::Function::UpdateRule,
      Assistant::Function::ApplyRule,
      Assistant::Function::PreviewRule
    ].each do |fn_class|
      assert_includes admin_classes, fn_class
      assert_not_includes guest_classes, fn_class
    end
  end

  test "guest registry keeps the rule read tools" do
    guest_classes = Assistant.function_classes(family_guest)

    assert_includes guest_classes, Assistant::Function::GetRules
    assert_includes guest_classes, Assistant::Function::GetRuleOptions
  end

  # Which built-in provider chat uses (Assistant.builtin_provider), over Provider::Registry's factories.
  test "Assistant.builtin_provider returns openai by default" do
    openai = mock("openai")
    Provider::Registry.stubs(:openai).returns(openai)
    Provider::Registry.stubs(:anthropic).returns(mock("anthropic"))
    Setting.stubs(:llm_provider).returns("openai")

    assert_same openai, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider returns anthropic when selected" do
    anthropic = mock("anthropic")
    Provider::Registry.stubs(:openai).returns(mock("openai"))
    Provider::Registry.stubs(:anthropic).returns(anthropic)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_same anthropic, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider falls back to the configured provider when the selected one is unconfigured" do
    openai = mock("openai")
    Provider::Registry.stubs(:openai).returns(openai)
    Provider::Registry.stubs(:anthropic).returns(nil)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_same openai, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider follows LLM_PROVIDER over a stored choice" do
    original = Setting.raw_llm_provider
    Setting.llm_provider = "openai"
    anthropic = mock("anthropic")
    Provider::Registry.stubs(:openai).returns(mock("openai"))
    Provider::Registry.stubs(:anthropic).returns(anthropic)

    with_env_overrides("LLM_PROVIDER" => "anthropic") do
      assert_same anthropic, Assistant.builtin_provider
    end
  ensure
    Setting.llm_provider = original
  end

  test "Assistant.builtin_provider returns nil when no provider is configured" do
    Provider::Registry.stubs(:openai).returns(nil)
    Provider::Registry.stubs(:anthropic).returns(nil)
    Setting.stubs(:llm_provider).returns("openai")

    assert_nil Assistant.builtin_provider
  end
end
