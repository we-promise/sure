require "test_helper"

# An instance endpoint or model deleted (by a reload or on the endpoint page) takes the
# households' keys, models and route entries on it with it, and says how many.
class Ai::FamilyDataTest < ActiveSupport::TestCase
  include AiTestHelper

  setup do
    @family = families(:dylan_family)
    @credential = @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key")
    @own = @credential.ai_family_models.create!(name: "gpt-5-nano", capabilities: %w[structured_output])
    @route = @family.ai_family_routes.create!(feature: "categorize")
    @route.entries.create!(position: 0, ai_family_model: @own)
    @route.entries.create!(position: 1, ai_model: ai_models(:gpt_mini))
  end

  test "dropping an endpoint deletes the keys, models and entries on it, turns off routes left empty, and records it" do
    endpoints = AiEndpoint.where(id: ai_endpoints(:openai))

    assert_difference -> { DebugLogEntry.count }, 1 do
      lost = Ai::FamilyData.removing(endpoints:, source: "test") { endpoints.destroy_all }
      assert_equal({ families: 1, keys: 1, models: 1, entries: 2, routes_off: 1 }, lost.to_h)
    end

    assert_not AiEndpointCredential.exists?(@credential.id)
    assert @route.reload.off?
    assert_empty @family.ai_routes_for(:categorize), "the feature must not move to the instance route"
    assert_equal 2, DebugLogEntry.last.metadata["entries"]
  end

  test "a deletion its caller rolls back records nothing and warns of nothing" do
    endpoints = AiEndpoint.where(id: ai_endpoints(:openai))
    Rails.logger.expects(:warn).with(regexp_matches(/Ai::FamilyData/)).never

    assert_no_difference -> { DebugLogEntry.count } do
      ApplicationRecord.transaction do
        Ai::FamilyData.removing(endpoints:, source: "test") { endpoints.destroy_all }
        raise ActiveRecord::Rollback
      end
    end
    assert AiEndpointCredential.exists?(@credential.id)
  end

  test "dropping an operator model deletes only its entries and keeps the route" do
    models = AiModel.where(id: ai_models(:gpt_mini))

    lost = Ai::FamilyData.removing(models:, source: "test") { models.destroy_all }

    assert_equal({ families: 1, keys: 0, models: 0, entries: 1, routes_off: 0 }, lost.to_h)
    assert_equal [ "gpt-5-nano" ], @route.reload.entries.map { _1.model.name }
    assert_not @route.off?
  end

  test "a kept list that isn't in use doesn't count as a feature that stops" do
    @route.update!(follows_chat: true)

    assert_equal 0, Ai::FamilyData.counts(endpoints: AiEndpoint.where(id: ai_endpoints(:openai))).routes_off
  end

  test "a reload that renames an endpoint counts what households lose" do
    canonical = Ai::Config::Structure.from_config(Ai::Config.current)
    canonical["endpoints"].find { _1["name"] == "openai" }["name"] = "openai2"
    canonical["routes"].transform_values! { |entries| entries.map { _1.merge("model" => _1["model"].sub(%r{\Aopenai/}, "openai2/")) } }

    assert_difference -> { AiEndpointCredential.count }, -1 do
      Ai::ConfigLoader.send(:write_tables, canonical)
    end
    assert_equal "Ai::ConfigLoader", DebugLogEntry.last.source
    assert @route.reload.off?
  end

  test "nothing household-owned on it records nothing" do
    models = AiModel.where(id: ai_models(:qwen))

    assert_no_difference(-> { DebugLogEntry.count }) { Ai::FamilyData.removing(models:, source: "test") { models.destroy_all } }
  end
end
