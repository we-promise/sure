class LlmUsage < ApplicationRecord
  belongs_to :family

  validates :provider, :model, :operation, presence: true
  validates :prompt_tokens, :completion_tokens, :total_tokens, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :estimated_cost, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  # One row per request; a call's requests share a call_id. Rows from before
  # call_id existed, and rows the per-provider usage recorders still write, have none: each is a
  # call of one request.
  CALL_KEY = "COALESCE(llm_usages.call_id, llm_usages.id)".freeze

  enum :status, { succeeded: "succeeded", failed: "failed", cancelled: "cancelled" }, validate: true

  # The per-provider usage recorders mark a failed request by its error in metadata, under a
  # symbol key until the row is saved and read back.
  before_validation -> { self.status = "failed" }, if: -> { succeeded? && metadata.is_a?(Hash) && metadata.with_indifferent_access[:error].present? }

  scope :for_family, ->(family) { where(family: family) }
  scope :for_operation, ->(operation) { where(operation: operation) }
  scope :recent, -> { order(created_at: :desc) }
  scope :for_date_range, ->(start_date, end_date) { where(created_at: start_date..end_date) }

  # Aggregate statistics for a family, counting calls rather than requests: a call RubyLLM or
  # the transport retried is still one call.
  def self.statistics_for_family(family, start_date: nil, end_date: nil)
    scope = for_family(family)
    scope = scope.for_date_range(start_date, end_date) if start_date && end_date

    # Exclude records with nil cost from cost calculations
    scope_with_cost = scope.where.not(estimated_cost: nil)

    calls_with_cost = scope_with_cost.distinct.count(Arel.sql(CALL_KEY))
    cost = scope_with_cost.sum(:estimated_cost).to_f
    total_cost = cost.round(2)
    avg_cost = calls_with_cost > 0 ? (cost / calls_with_cost).round(4) : 0.0   # from the unrounded total

    {
      total_calls: scope.distinct.count(Arel.sql(CALL_KEY)),
      total_requests: scope.count,
      calls_with_cost: calls_with_cost,
      total_prompt_tokens: scope.sum(:prompt_tokens),
      total_completion_tokens: scope.sum(:completion_tokens),
      total_tokens: scope.sum(:total_tokens),
      total_cost: total_cost,
      avg_cost: avg_cost,
      by_operation: scope_with_cost.group(:operation).sum(:estimated_cost).transform_values { |v| v.to_f.round(2) },
      by_model: scope_with_cost.group(:model).sum(:estimated_cost).transform_values { |v| v.to_f.round(2) }
    }
  end

  # The most recent calls in scope, newest first, each with all its requests in order, even one
  # outside the date range (a retry just after midnight).
  # @return [Array<LlmUsage::Call>]
  def self.recent_calls(limit: 100)
    keys = group(Arel.sql(CALL_KEY)).order(Arel.sql("MAX(llm_usages.created_at) DESC")).limit(limit).pluck(Arel.sql(CALL_KEY))
    history = unscope(where: :created_at)
    requests = history.where(id: keys).or(history.where(call_id: keys)).order(:created_at).group_by { _1.call_id || _1.id }

    keys.filter_map { requests[_1] }.map { LlmUsage::Call.new(_1) }
  end

  # Format cost as currency
  def formatted_cost
    estimated_cost.nil? ? "N/A" : "$#{estimated_cost.round(4)}"
  end

  # Get the HTTP status code from metadata
  def http_status_code
    metadata&.dig("http_status_code")
  end

  # Get the error message from metadata
  def error_message
    metadata&.dig("error")
  end

  # Estimate cost for auto-categorizing a batch of transactions
  # Based on typical token usage patterns:
  # - ~100 tokens per transaction in the prompt
  # - ~50 tokens per category
  # - ~50 tokens for completion per transaction
  # Priced at the model's input and output rates: its own (AiModel's) where set, otherwise RubyLLM's
  # registry. Returns nil when either rate is unknown.
  # @param model [Ai::Config::Model] the model the categorize route uses
  # @return [Float, nil] approximate total USD cost across categorization requests
  def self.estimate_auto_categorize_cost(transaction_count:, category_count:, model:)
    return 0.0 if transaction_count.zero?

    # Estimate tokens
    base_prompt_tokens = 150 # System message and instructions
    estimated_prompt_tokens = base_prompt_tokens + transaction_count * 100 + category_count * 50
    # Completion tokens: roughly one category name per transaction
    estimated_completion_tokens = transaction_count * 50

    input, output = rates(model)
    return unless input && output

    ((estimated_prompt_tokens * input + estimated_completion_tokens * output) / 1_000_000.0).round(6)
  end

  # [input, output] USD per million tokens for `model`, nil where unknown.
  def self.rates(model)
    provider = model.endpoint.ruby_llm_provider
    listed = RubyLLM.models.find(model.name, provider:) if provider && !Ai::PriceOverrides.unknown?(provider, model.name)
    %i[input output].map { model.prices[_1] || listed&.price(_1) }
  rescue RubyLLM::ModelNotFoundError
    %i[input output].map { model.prices[_1] }
  end
end
