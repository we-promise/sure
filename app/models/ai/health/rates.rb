# How often each model's calls went wrong in the last week, per row of the AI features page, on the operator's keys:
# answers that couldn't be used, and calls it took over from another model because that one was down
# or gave an unusable answer. A call is counted once, however many requests it took; cancelled and
# interrupted requests aren't counted. Read from llm_usages, where Ai::CallContext records the
# route a call took over from.
module Ai::Health::Rates
  WINDOW = 7.days

  Row = Data.define(:endpoint, :model, :feature, :calls, :unusable, :failed_over, :escalated) do
    # The share of this row's calls, as a whole percentage.
    def percent(kind) = (public_send(kind) * 100.0 / calls).round
  end

  module_function

  def rows
    counted = LlmUsage.where(created_at: WINDOW.ago.., family_key: false, status: %w[succeeded failed]).where.not(call_id: nil)
    counted.group(:provider, :model, :operation).order(:provider, :model, :operation)
           .pluck(:provider, :model, :operation, *[
             "COUNT(DISTINCT call_id)",
             "COUNT(DISTINCT call_id) FILTER (WHERE metadata->>'error_class' = '#{Ai::Error::InvalidOutput.name}')",
             "COUNT(DISTINCT call_id) FILTER (WHERE metadata ? 'failed_over_from')",
             "COUNT(DISTINCT call_id) FILTER (WHERE metadata ? 'escalated_from')"
           ].map { Arel.sql(_1) })
           .group_by { |endpoint, model, operation, *| [ endpoint, model, Ai::Routes.usage_feature(operation) ] }
           # The rows of a feature's operations add up: a call belongs to one operation.
           .map { |key, rows| Row.new(*key, *rows.map { _1.drop(3) }.transpose.map(&:sum)) }
  end
end
