require "application_system_test_case"

class Settings::CategorizationProviderTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @family = @user.family
    # The settings page is guarded by self_hosted?, and the panel itself is
    # behind the preview gate.
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    # The host's CATEGORIZATION_PROVIDER would lock the selector to its own value.
    @categorization_provider = ENV.delete("CATEGORIZATION_PROVIDER")
  end

  teardown do
    Setting.categorization_provider = nil
    ENV["CATEGORIZATION_PROVIDER"] = @categorization_provider if @categorization_provider
  end

  test "the panel is hidden until a user opts into preview features" do
    set_preview_features(false)

    visit settings_hosting_path

    assert_selector "h1", text: "Self-Hosting"
    assert_no_text "Transaction Categorization"
  end

  # One choice for every family on the instance.
  test "an opted-in super admin switches the instance onto Jev and back" do
    @user.update!(role: :super_admin)
    set_preview_features(true)

    visit settings_hosting_path

    assert_text "Transaction Categorization"
    assert_text "for every family on this instance"
    assert_equal "llm", Ai::LegacyEnvConfig.categorization_provider

    # The select auto-submits on change, so choosing an option is the whole
    # interaction — there is no save button to press.
    select "Jev (TypeSafe)", from: "Categorization provider"
    assert_text "Data sharing"
    assert_equal "jev", Setting.categorization_provider

    select "AI provider (OpenAI or Anthropic)", from: "Categorization provider"
    assert_no_text "Data sharing"
    assert_equal "llm", Setting.categorization_provider
  end

  test "shadow results say there is no data rather than showing zero agreement" do
    # An empty table or a bare 0% reads as "the providers never agree", which is
    # the opposite of "nothing has been sampled yet".
    set_preview_features(true)

    visit settings_hosting_path

    assert_text "No comparisons recorded yet"
    assert_no_text "% agreement across"
  end

  test "shadow results summarise recorded comparisons" do
    set_preview_features(true)
    groceries = @family.categories.find_or_create_by!(name: "Groceries")
    restaurants = @family.categories.find_or_create_by!(name: "Restaurants & Bars")
    coffee = @family.categories.find_or_create_by!(name: "Coffee")
    route = ->(endpoint) { { endpoint:, model: "test-model" } }
    @family.ai_comparisons.create!(
      feature: "categorize", primary_route: route.("openai"), shadow_route: route.("jev"),
      primary_value: groceries.id, shadow_value: restaurants.id, shadow_confidence: 0.52, agreed: false
    )
    @family.ai_comparisons.create!(
      feature: "categorize", primary_route: route.("openai"), shadow_route: route.("jev"),
      primary_value: coffee.id, shadow_value: coffee.id, shadow_confidence: 0.97, agreed: true
    )

    visit settings_hosting_path

    assert_text "50.0% agreement across 2 sampled transactions"
    assert_text "openai/test-model chose Groceries; jev/test-model chose Restaurants & Bars"
    assert_text "confidence 0.52"
  end

  test "a family admin sees the instance's choice but can't change it" do
    Setting.categorization_provider = "jev"
    set_preview_features(true)

    visit settings_hosting_path

    assert_select "Categorization provider", selected: "Jev (TypeSafe)", disabled: true
  end

  test "the tuning controls state what they cost" do
    @user.update!(role: :super_admin)
    set_preview_features(true)

    visit settings_hosting_path

    # Shadow mode doubles spend; that must be on the page, not buried in docs.
    assert_text "doubles the API spend"
    assert_field "family[categorization_shadow_rate]"

    # The threshold only means something for a provider that reports confidence.
    assert_no_field "family[categorization_confidence_threshold]"
    select "Jev (TypeSafe)", from: "Categorization provider"
    assert_field "family[categorization_confidence_threshold]"
    assert_text "left uncategorized, so a later run can try again"
  end

  test "credentials appear inside the panel only once Jev is selected" do
    # The key field used to live in a separate panel below, so an operator could
    # enter a key and have nothing happen. Selecting the provider and giving it
    # a key are one task and belong in one place.
    # The credentials are instance-wide, so only a super admin is offered them.
    @user.update!(role: :super_admin)
    set_preview_features(true)

    visit settings_hosting_path

    # Matched by field name, not label: the Anthropic panel on the same page
    # also labels its token "API Key".
    assert_no_field "setting[jev_api_key]"

    select "Jev (TypeSafe)", from: "Categorization provider"

    assert_field "setting[jev_api_key]"
    assert_field "setting[jev_endpoint]"
    assert_field "setting[jev_model]"
  end

  test "selecting Jev without an API key warns that categorization will not switch" do
    @user.update!(role: :super_admin)
    set_preview_features(true)
    Ai::LegacyEnvConfig::Jev.stubs(:configured?).returns(false)

    visit settings_hosting_path
    select "Jev (TypeSafe)", from: "Categorization provider"

    assert_text "Jev is selected but has no API key configured"
  end

  private
    def set_preview_features(enabled)
      @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => enabled))
    end
end
