# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261217000001_rename_llm_usage_operations_to_feature_keys")

class RenameLlmUsageOperationsToFeatureKeysMigrationTest < ActiveSupport::TestCase
  test "old names become feature keys; current and unknown names stay" do
    names = RenameLlmUsageOperationsToFeatureKeys::FEATURE_KEYS.merge("chat" => "chat", "categorize" => "categorize", "something_old" => "something_old")
    ids = names.keys.map { LlmUsage.create!(family: families(:dylan_family), provider: "openai", model: "gpt-4.1", operation: _1).id }

    ActiveRecord::Migration.suppress_messages { RenameLlmUsageOperationsToFeatureKeys.new.migrate(:up) }

    assert_equal names.values, ids.map { LlmUsage.find(_1).operation }
  end

  test "every new name is a feature" do
    assert_empty RenameLlmUsageOperationsToFeatureKeys::FEATURE_KEYS.values.map(&:to_sym) - Ai::Routes::MATRIX.keys
  end
end
