class LlmUsage < ApplicationRecord
  belongs_to :family

  validates :provider, :model, :operation, presence: true
  validates :prompt_tokens, :completion_tokens, :total_tokens, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :estimated_cost, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  # One row per request; a call's requests share a call_id. Rows from before call_id existed have
  # none: each is a call of one request.
  CALL_KEY = "COALESCE(llm_usages.call_id, llm_usages.id)".freeze

  enum :status, { succeeded: "succeeded", failed: "failed", cancelled: "cancelled" }, validate: true

  scope :recent, -> { order(created_at: :desc) }
  scope :for_date_range, ->(start_date, end_date) { where(created_at: start_date..end_date) }

  # Totals of the rows in scope, counting calls rather than requests: a call RubyLLM or
  # the transport retried is still one call. The costs are nil when no call has a known price.
  def self.statistics
    priced = where.not(estimated_cost: nil)
    calls_with_cost = priced.distinct.count(Arel.sql(CALL_KEY))
    cost = priced.sum(:estimated_cost).to_f if calls_with_cost.positive?

    {
      total_calls: distinct.count(Arel.sql(CALL_KEY)),
      total_requests: count,
      calls_with_cost: calls_with_cost,
      total_prompt_tokens: sum(:prompt_tokens),
      total_completion_tokens: sum(:completion_tokens),
      total_tokens: sum(:total_tokens),
      total_cost: cost&.round(2),
      avg_cost: cost&./(calls_with_cost)&.round(4)   # from the unrounded total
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
