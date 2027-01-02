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
    assert_equal "Categories is unavailable: gpu can't be reached. See Settings → Server AI.", status(:categorize).message_for(users(:sure_support_staff))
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

  test "a feature that sent something else before its models were removed isn't paused, as nothing can run" do
    use_ai_routes(embed: [])
    @family.ai_consents["embed"]["sends"] = %w[whole_documents search_query]
    @family.save!

    assert_equal [ :unavailable, false ], status(:embed).then { [ _1.state, _1.stopped? ] }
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

  test "an instance with both kinds of chat is down only when neither answers" do
    use_ai_routes(chat: %w[gpu/qwen3-8b agent/openclaw/main])
    builtin, agent = Ai::Config.current.routes_for(:chat).partition { !_1.agent? }.map(&:sole)

    Ai::DownMarks.mark(builtin, Ai::Error::Unreachable.new("refused"))
    assert_equal :on, Ai::FeatureStatus.for_instance[:chat].state, "the external assistant still answers"

    Ai::DownMarks.mark(agent, Ai::Error::Unreachable.new("refused"))
    assert_equal :down, Ai::FeatureStatus.for_instance[:chat].state
  end

  test "an external assistant that serves only another member still shows the household's chat as down" do
    endpoint = ai_endpoint(name: "agent", agent: true, agent_settings: { allowed_emails: [ users(:family_member).email.downcase ] })
    agent = Ai::Route.new(feature: :chat, model: ai_model(name: "openclaw/main", endpoint:))
    Ai::Config.override = Ai::Config.new(endpoints: [ endpoint ], models: [ agent.model ], routes: { chat: [ agent ] })
    @family.update!(assistant_type: "external")
    assert_equal :on, status(:chat).state, "it serves a member, though not the admin asking"

    Ai::DownMarks.mark(agent, Ai::Error::Unreachable.new("refused"))
    assert_equal :down, status(:chat).state
  end

  test "chat is on while any member's assistant is up, whoever asks" do
    routes = { "mine" => @admin, "theirs" => users(:family_member) }.map do |name, user|
      Ai::Route.new(feature: :chat, model: ai_model(name: "openclaw/#{name}",
                                                   endpoint: ai_endpoint(name:, base_url: "http://#{name}.test/v1", agent: true, agent_settings: { allowed_emails: [ user.email.downcase ] })))
    end
    Ai::Config.override = Ai::Config.new(endpoints: routes.map(&:endpoint), models: routes.map(&:model), routes: { chat: routes })
    @family.update!(assistant_type: "external")

    Ai::DownMarks.mark(routes.first, Ai::Error::Unreachable.new("refused"))

    assert_equal :on, status(:chat).state
  end

  test "an external assistant at its spending limit doesn't keep the instance's chat on" do
    agent = ai_model(name: "openclaw/main", endpoint: ai_endpoint(name: "agent", agent: true, monthly_cost_cap: 0))
    Ai::Config.override = Ai::Config.new(endpoints: [ agent.endpoint ], models: [ agent ], routes: { chat: [ Ai::Route.new(feature: :chat, model: agent) ] })

    chat = Ai::FeatureStatus.for_instance[:chat]
    assert_equal [ :unavailable, :cost_cap_reached, true ], [ chat.state, chat.availability.reason, chat.stopped? ]
  end

  test "every error that marks a model down has words" do
    Ai::DownMarks::FAILOVER.each { assert I18n.exists?("ai.down.#{_1.name.demodulize.underscore}", :en), _1.name }
  end

  private
    def status(key) = Ai::FeatureStatus.for_family(@family, user: @admin).fetch(key)
end
