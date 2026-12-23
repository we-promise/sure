# How often each model's calls on the operator's keys went wrong in the last week, by feature:
# answers that couldn't be used, and calls it took over from a model that was down or gave an
# unusable answer. A call counts once, however many requests it took; cancelled ones don't count.
module Ai::Health::Rates
  WINDOW = 7.days

  Row = Data.define(:endpoint, :model, :feature, :calls, :unusable, :failed_over, :escalated) do
    # The share of this row's calls, as a whole percentage.
    def percent(count) = (count * 100.0 / calls).round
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
           .group_by { |endpoint, model, operation, *| [ endpoint, model, feature(operation) ] }
           .map { |key, rows| Row.new(*key, *rows.map { _1.drop(3) }.transpose.map(&:sum)) }
  end

  # A call belongs to one operation, so the rows of a feature's operations (indexing documents and
  # searching them) add up. An older operation that has no row keeps its name.
  def feature(operation)
    key = operation.to_sym
    return operation unless Ai::Routes::MATRIX.key?(key)

    Ai::Routes::SHADOW_FEATURES.include?(key) ? key : Ai::Routes.row_key(key)
  end
end
