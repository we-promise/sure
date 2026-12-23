# A model on an endpoint: what it can do, its budgets, and the prices that replace RubyLLM's
# registry prices for it (per million tokens; blank keeps the registry's).
class AiModel < ApplicationRecord
  PRICES = { input: :input_cost_per_mtok, output: :output_cost_per_mtok,
             cache_read: :cache_read_cost_per_mtok, cache_write: :cache_write_cost_per_mtok }.freeze

  belongs_to :ai_endpoint
  has_many :ai_routes, dependent: :destroy

  validates :name, presence: true, uniqueness: { scope: :ai_endpoint_id }
  validates :batch_size, numericality: { only_integer: true, in: 1..Ai::Config::MAX_INTEGER }
  validates :context_window, :max_output_tokens, :embedding_dimensions,
            numericality: { only_integer: true, in: 1..Ai::Config::MAX_INTEGER }, allow_nil: true
  validates :ocr_prompt, inclusion: { in: Ai::Config::Model::OCR_PROMPTS }, allow_nil: true
  validates(*PRICES.values, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true)
  validate :capabilities_known

  after_commit { Ai::Config.expire }

  def capable?(*needed) = needed.flatten.all? { capabilities.include?(_1.to_s) }

  # The prices set for this model, by kind (Ai::Config::Model::PRICE_KINDS).
  def prices = PRICES.filter_map { |kind, column| [ kind, public_send(column).to_f ] unless public_send(column).nil? }.to_h

  def to_config(endpoint)
    Ai::Config::Model.new(endpoint:, name:, capabilities:, context_window:, max_output_tokens:, batch_size:,
                          embedding_dimensions:, ocr_prompt:, prices:)
  end

  private
    def capabilities_known
      unknown = capabilities - Ai::Config::Model::CAPABILITIES
      errors.add(:capabilities, :inclusion, value: unknown.join(", ")) if unknown.any?
    end
end
