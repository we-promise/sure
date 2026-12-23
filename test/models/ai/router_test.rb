require "test_helper"

class Ai::RouterTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
  end

  test "chat, bills and document search need the person's own AI switch" do
    use_ai_routes
    assert_equal %i[chat bill_setup extract_pdf embed search_documents],
                 Ai::Routes.features.select { Ai::Routes.fetch(_1)[:consent] == :user }

    @user.update!(ai_enabled: false)
    %i[chat bill_setup embed search_documents].each do |feature|
      assert_equal :user_disabled, Ai.availability(feature, family: @family, user: @user).reason, feature
    end
    assert_equal :user_disabled, Ai.availability(:bill_setup, family: @family).reason
  end

  test "uploading a PDF for import is the request: reading it and its search copy need no switch" do
    use_ai_routes
    @user.update!(ai_enabled: false)

    assert Ai.available?(:extract_pdf, family: @family, user: @user)
    assert Ai.available?(:extract_pdf, family: @family)
    assert Ai.available?(:embed, family: @family)
    assert_equal :user_disabled, Ai.availability(:search_documents, family: @family).reason
  end

  test "every feature needs its row on the family's AI features page, whoever asks" do
    use_ai_routes
    assert_equal %i[categorize shadow_categorize detect_merchants enhance_merchants],
                 Ai::Routes.features.select { Ai::Routes.fetch(_1)[:consent] == :family }

    @family.update!(ai_consents: {})
    Ai::Routes.features.each do |feature|
      assert_equal :no_family_consent, Ai.availability(feature, family: @family, user: @user).reason, feature
    end

    @family.consent_ai!(Ai::Routes::CONSENT_ROWS + [ :shadow_categorize ], by: @user)
    Ai::Routes.features.each { assert Ai.available?(_1, family: @family, user: @user), _1 }
  end

  test "a member's switch doesn't turn on a row the family left off, and an admin's switch isn't the family's consent" do
    use_ai_routes
    @family.withdraw_ai_consent!(%i[chat categorize])

    assert_equal :no_family_consent, Ai.availability(:chat, family: @family, user: @user).reason
    assert_equal :no_family_consent, Ai.availability(:categorize, family: @family).reason
    assert Ai.available?(:bill_setup, family: @family, user: @user)
  end

  test "a row that now sends more than the family agreed to asks again; one that sends less doesn't" do
    use_ai_routes
    @family.update!(ai_consents: @family.ai_consents.merge("categorize" => { "sends" => %w[transaction_names], "at" => Time.current.iso8601, "by" => nil }))

    availability = Ai.availability(:categorize, family: @family)
    assert_equal :consent_outdated, availability.reason
    assert_not availability.offered?
    assert_includes availability.message_for(@user), "AI features"
    assert_equal %w[transaction_notes transaction_amounts transaction_types merchant_names category_names], @family.ai_consent_additions(:categorize)

    @family.consent_ai!(:categorize, by: @user)
    assert Ai.available?(:categorize, family: @family)

    @family.update!(ai_consents: @family.ai_consents.merge("categorize" => @family.ai_consents["categorize"].merge("sends" => Ai::Routes.sends_for(:categorize).map(&:to_s) + %w[retired_field])))
    assert Ai.available?(:categorize, family: @family)
  end

  test "family consent doesn't stand in for a user's own switch" do
    use_ai_routes
    @user.update!(ai_enabled: false)
    users(:family_member).update!(role: "admin", ai_enabled: true)

    assert Ai.available?(:categorize, family: @family)
    assert_equal :user_disabled, Ai.availability(:search_documents, family: @family, user: @user).reason
  end

  test "the switch is the column, not whether chat works" do
    @family.withdraw_ai_consent!(:chat)

    use_ai_routes
    assert Ai.available?(:bill_setup, family: @family, user: @user)
  end

  test "a family with its Chat row off has no chat, and keeps its other features" do
    use_ai_routes
    @family.withdraw_ai_consent!(:chat)

    availability = Ai.availability(:chat, family: @family, user: @user)
    assert_equal :no_family_consent, availability.reason
    assert_not availability.offered?
    assert Ai.available?(:categorize, family: @family)
  end

  test "chat is offered to someone who hasn't turned AI on, and not when no model can chat" do
    use_ai_routes
    @user.update!(ai_enabled: false)
    assert Ai.availability(:chat, family: @family, user: @user).offered?
    assert Ai.availability(:chat, family: @family).offered?

    use_ai_routes(chat: %w[embed/nomic-embed-text])
    assert_equal :capability_missing, Ai.availability(:chat, family: @family).reason, "the setup's answer comes before consent"
  end

  test "an agent endpoint serves chat only for families whose chat mode is external" do
    use_ai_routes(chat: %w[agent/openclaw/main])
    @family.update!(assistant_type: "builtin")
    assert_equal :not_configured, Ai.availability(:chat, family: @family, user: @user).reason

    @family.update!(assistant_type: "external")
    assert_equal "openclaw/main", Ai.plan(:chat, family: @family, user: @user).model.name

    use_ai_routes(chat: %w[openai/gpt-4.1-mini])
    assert_equal :not_configured, Ai.availability(:chat, family: @family, user: @user).reason
  end

  test "an agent endpoint serves only its allowed emails" do
    agent = Ai::Config::Endpoint.new(name: :agent, protocol: :compatible, agent: true,
                                     agent_settings: { allowed_emails: [ "someone@example.com" ] })
    model = Ai::Config::Model.new(endpoint: agent, name: "openclaw/main")
    config = Ai::Config.new(endpoints: [ agent ], models: [ model ],
                            routes: { chat: [ Ai::Route.new(feature: :chat, model:) ] })
    @family.update!(assistant_type: "external")

    assert_equal :not_configured, Ai::Router.new(family: @family, user: @user, config:).resolve(:chat).reason
    @user.email = "Someone@example.com"
    assert_kind_of Ai::Plan, Ai::Router.new(family: @family, user: @user, config:).resolve(:chat)
  end

  test "the message tells an instance admin what to set up and anyone else only why" do
    availability = Ai::Availability.unavailable(:enhance_merchants, :not_configured)
    admin = users(:family_admin)
    admin.stubs(:manages_instance_settings?).returns(true)
    member = users(:family_member)

    assert_includes availability.message_for(admin), "Settings"
    assert_includes availability.message_for(admin), "Merchants"
    assert_not_includes availability.message_for(member), "Settings"
    assert_nil Ai::Availability.available(:chat).message_for(member)
  end

  test "PDF import with only an OCR model isn't available: something has to read the transcription" do
    endpoint = ai_endpoint(name: "mistral", preset: :mistral, base_url: nil)
    ocr = ai_model(name: "mistral-ocr-latest", endpoint:, capabilities: %i[ocr])
    Ai::Config.override = AiTestHelper.build_ai_config([ ocr ], { extract_pdf: [ "mistral/mistral-ocr-latest" ] })

    assert_equal :capability_missing, Ai.availability(:extract_pdf, family: @family, user: @user).reason
  end

  test "a family feature asked with no family, as an eval does, needs no family's consent" do
    use_ai_routes
    @family.update!(ai_consents: {})

    assert_nil Ai::Consent.denial(:categorize, family: nil, user: nil)
    assert_equal :no_family_consent, Ai.availability(:categorize, family: @family).reason
  end

  test "without family consent, a member is told a family admin turns it on, and the admin where" do
    availability = Ai::Availability.unavailable(:categorize, :no_family_consent)

    assert_includes availability.message_for(users(:family_member)), "Categories"
    assert_includes availability.message_for(users(:family_member)), "family admin"
    assert_includes availability.message_for(users(:family_admin)), "Settings → AI features"
  end
end
