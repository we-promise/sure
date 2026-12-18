# What each feature used on each model, the costliest first: the calls, tokens and cost of the
# llm_usages in a scope. A feature's operations add up (Ai::Routes.usage_feature).
module LlmUsage::Breakdown
  # cost: nil when no call has a known price, which isn't the same as costing nothing.
  Row = Data.define(:feature, :endpoint, :model, :calls, :priced_calls, :input_tokens, :output_tokens, :cost) do
    def unpriced_calls = calls - priced_calls

    def cost_per_call = (cost / priced_calls if cost)
  end

  COUNTS = [
    "COUNT(DISTINCT #{LlmUsage::CALL_KEY})",
    "COUNT(DISTINCT #{LlmUsage::CALL_KEY}) FILTER (WHERE estimated_cost IS NOT NULL)",
    "SUM(prompt_tokens)",
    "SUM(completion_tokens)",
    "SUM(estimated_cost)"
  ].map { Arel.sql(_1) }.freeze

  module_function

  # @param usages [ActiveRecord::Relation] llm_usages
  # @return [Array<Row>]
  def rows(usages)
    to_rows(usages.group(:operation, :provider, :model).pluck(:operation, :provider, :model, *COUNTS))
  end

  # @return [Hash{String => Array<Row>}] each family's rows, by its id, in one query
  def rows_by_family(usages)
    usages.group(:family_id, :operation, :provider, :model).pluck(:family_id, :operation, :provider, :model, *COUNTS)
          .group_by(&:first).transform_values { |tuples| to_rows(tuples.map { _1.drop(1) }) }
  end

  def to_rows(tuples)
    tuples.group_by { |operation, endpoint, model, *| [ Ai::Routes.usage_feature(operation), endpoint, model ] }
          .map { |key, group| Row.new(*key, *group.map { _1.drop(3) }.transpose.map { |values| values.compact.sum if values.any? }) }
          .sort_by { [ -(_1.cost || 0), -(_1.input_tokens + _1.output_tokens), _1.feature.to_s, _1.model ] }
  end
  private_class_method :to_rows
end
