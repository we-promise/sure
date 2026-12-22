require "test_helper"

class Ai::ChatFollowersTest < ActiveSupport::TestCase
  test "before a page saves, a feature whose list is chat's follows it, and any other keeps its own" do
    AiRoute.where(feature: "categorize").update_all(ai_model_id: ai_models(:jev_latest).id)

    config = Ai::Config.from_tables

    assert_not config.follows_chat?(:categorize)
    assert_equal %w[jev-latest], names(config, :categorize)
    assert config.follows_chat?(:bill_setup)
  end

  test "a feature left without a model isn't given chat's by an upgrade" do
    AiRoute.where(feature: "bill_setup").delete_all

    config = Ai::Config.from_tables

    assert_not config.follows_chat?(:bill_setup)
    assert_equal :no_model, config.route_status(:bill_setup)
  end

  test "an entry's own settings make a list its own, unless they are what the feature would pick" do
    AiRoute.find_by(feature: "categorize").update!(prompt: "categorize_transactions")
    AiRoute.find_by(feature: "extract_pdf").update!(json_mode: "json_object")

    config = Ai::Config.from_tables

    assert config.follows_chat?(:categorize)
    assert_not config.follows_chat?(:extract_pdf)
  end

  test "a following feature changes with chat: its order and thinking, without agents, chat's prompt or models that can't do it" do
    ai_models(:gpt_mini).update!(capabilities: %w[tools streaming])
    ai_models(:qwen).update!(capabilities: %w[tools streaming structured_output thinking])
    follow(:categorize)
    Ai::ConfigEdit.call { AiRoute.create!(feature: "chat", position: 2, ai_model: ai_models(:qwen), reasoning_effort: "low", prompt: "chat_system") }

    route = Ai::Config.from_tables.routes_for(:categorize).sole

    assert_equal [ "qwen3-8b", "low", nil ], [ route.model.name, route.reasoning_effort, route.prompt ]
  end

  test "enhancing merchants follows with finding them" do
    AiRoute.where(feature: "chat", position: 0).update_all(ai_model_id: ai_models(:qwen).id)
    follow(:detect_merchants)

    assert_equal %w[qwen3-8b], names(Ai::Config.from_tables, :enhance_merchants)
  end

  test "a feature's own list comes back when it stops following" do
    AiRoute.where(feature: "categorize").update_all(ai_model_id: ai_models(:qwen).id)
    follow(:categorize)
    assert_equal %w[gpt-4.1-mini], names(Ai::Config.from_tables, :categorize)

    Ai::ConfigEdit.call { Ai::ChatFollowers.set(:categorize, follows: false) }

    assert_equal %w[qwen3-8b], names(Ai::Config.from_tables, :categorize)
  end

  test "losing its last model stops a feature that has its own list; it doesn't move to chat's" do
    AiRoute.where(feature: "categorize").update_all(ai_model_id: ai_models(:qwen).id)

    Ai::ConfigEdit.call { ai_models(:qwen).destroy! }

    assert_equal :no_model, Ai::Config.from_tables.route_status(:categorize)
  end

  test "a page's change to chat reaches the features that followed it, and only those" do
    AiRoute.where(feature: "bill_setup").update_all(ai_model_id: ai_models(:qwen).id)

    Ai::ConfigEdit.call { AiRoute.find_by(feature: "chat", position: 0).update!(ai_model: ai_models(:qwen)) }
    Ai::ConfigEdit.call { AiRoute.find_by(feature: "bill_setup").update!(ai_model: ai_models(:gpt_mini)) }

    config = Ai::Config.from_tables
    assert_equal %w[qwen3-8b], names(config, :categorize)
    assert_equal %w[gpt-4.1-mini], names(config, :bill_setup)
  end

  test "a loaded configuration decides again, whatever a page chose before" do
    follow(:categorize)
    structure = Ai::Config::Structure.from_config(Ai::Config.from_tables)
    structure["routes"]["categorize"] = [ { "model" => "gpu/qwen3-8b" } ]

    Ai::ConfigLoader.load!(structure, source: :config_file)

    assert_equal %w[qwen3-8b], names(Ai::Config.from_tables, :categorize)
  ensure
    Setting.ai_config_source = "ui"
  end

  private
    def follow(feature) = Ai::ConfigEdit.call { Ai::ChatFollowers.set(feature, follows: true) }

    def names(config, feature) = config.routes_for(feature).map { _1.model.name }
end
