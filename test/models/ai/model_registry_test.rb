require "test_helper"

class Ai::ModelRegistryTest < ActiveSupport::TestCase
  setup do
    @store = Ai::ModelRegistry.registry_store
  end

  test "a new RubyLLM version upserts the gem's models and keeps every other row" do
    Setting.ruby_llm_registry_version = "0.0.1"
    local = @store.create!(model_id: "qwen3-8b", name: "qwen3-8b", provider: "sure_gpu", family: "qwen")
    stale = @store.find_or_create_by!(model_id: "gpt-4.1", provider: "openai") { _1.name = "old name" }
    stale.update_columns(name: "old name")

    Ai::ModelRegistry.refresh!

    assert local.reload.persisted?
    assert_not_equal "old name", stale.reload.name
    assert_equal RubyLLM::VERSION, Setting.ruby_llm_registry_version
  end

  test "the same version does nothing" do
    Setting.ruby_llm_registry_version = RubyLLM::VERSION
    @store.expects(:upsert_all).never

    Ai::ModelRegistry.refresh!
  end
end
