require "test_helper"

class Ai::FeatureStatusTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
  end

  test "a feature is down when every model it could use is marked, and says which server and why" do
    use_ai_routes(categorize: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    gpu, openai = Ai::Config.current.routes_for(:categorize)
    Ai::DownMarks.mark(gpu, Ai::Error::Unreachable.new("refused"))
    assert_equal :on, status(:categorize).state, "the second model still answers"

    Ai::DownMarks.mark(openai, Ai::Error::NoCredit.new("402"))

    assert_equal :down, status(:categorize).state
    assert status(:categorize).stopped?
    assert_equal "Categories is unavailable: gpu can't be reached. See Settings → AI health.", status(:categorize).message_for(users(:sure_support_staff))
    assert_equal "Categories is unavailable: gpu can't be reached.", status(:categorize).message_for(@admin), "a household can't open AI health"
  end

  test "a feature off, not set up, or sending more than was agreed is told apart" do
    @family.withdraw_ai_consent!(:bill_setup)
    use_ai_routes(categorize: [])
    @family.ai_consents["embed"]["sends"] = []
    @family.save!

    assert_equal :off, status(:bill_setup).state
    assert_equal [ :unavailable, false ], status(:categorize).then { [ _1.state, _1.stopped? ] }, "never set up, so it didn't stop"
    assert_equal [ :outdated, true ], status(:embed).then { [ _1.state, _1.stopped? ] }
  end

  test "a spending limit that's reached stopped the feature" do
    Ai::Router.any_instance.stubs(:resolve).returns(Ai::Availability.unavailable(:categorize, :cost_cap_reached))

    assert status(:categorize).stopped?
  end

  test "the admin's own AI switch says nothing about the household's features" do
    @admin.update!(ai_enabled: false)

    assert_equal :on, status(:chat).state
    Ai::Config.current.routes_for(:chat).each { Ai::DownMarks.mark(_1, Ai::Error::Unreachable.new("refused")) }
    assert_equal :down, status(:chat).state
  end

  test "the instance's features are judged without any household's agreement" do
    use_ai_routes(categorize: [], chat: %w[agent/openclaw/main])

    features = Ai::FeatureStatus.for_instance

    assert_equal :unavailable, features[:categorize].state
    assert_equal :on, features[:chat].state, "an external assistant answers chats"
    assert_equal :on, features[:embed].state
  end

  test "every error that marks a model down has words" do
    Ai::DownMarks::FAILOVER.each { assert I18n.exists?("ai.down.#{_1.name.demodulize.underscore}", :en), _1.name }
  end

  private
    def status(key) = Ai::FeatureStatus.for_family(@family, user: @admin).fetch(key)
end
