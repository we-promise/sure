# A model on an endpoint: what it can do, its budgets, and the prices that replace RubyLLM's
# registry prices for it (per million tokens; blank keeps the registry's).
class AiModel < ApplicationRecord
  PRICES = { input: :input_cost_per_mtok, output: :output_cost_per_mtok,
             cache_read: :cache_read_cost_per_mtok, cache_write: :cache_write_cost_per_mtok }.freeze

  belongs_to :ai_endpoint
  has_many :ai_routes, dependent: :destroy
  has_many :ai_family_route_entries, dependent: :destroy

  validates :name, presence: true, uniqueness: { scope: :ai_endpoint_id }
  validates :batch_size, numericality: { only_integer: true, greater_than: 0 }
  validates :context_window, :max_output_tokens, :embedding_dimensions,
            numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :ocr_prompt, inclusion: { in: Ai::Config::Model::OCR_PROMPTS }, allow_nil: true
  validates :search_threshold, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
  validates(*PRICES.values, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true)
  validate :capabilities_known

  after_commit { Ai::Config.expire }

  # The columns a structure's model entry (Ai::Config::Structure, a preset) sets.
  def self.attributes_from(entry)
    prices = entry["prices"].to_h
    entry.except("prices").merge(PRICES.to_h { |kind, column| [ column.to_s, prices[kind.to_s] ] })
  end

  # Whether a spending limit can count this model's spend: a price of its own, else RubyLLM's.
  def priced?
    return true if [ input_cost_per_mtok, output_cost_per_mtok ].any?

    provider = ai_endpoint&.to_config&.ruby_llm_provider or return false
    Ai::RubyLlmInternals.registry_price(name, provider:, kind: :input).present?
  end

  def capable?(*needed) = needed.flatten.all? { capabilities.include?(_1.to_s) }

  # Whether a route for `feature` may list this model: an agent answers chat only; any other model
  # needs what the feature needs (either part, for a feature with parts).
  def serves?(feature)
    return feature.to_s == "chat" if ai_endpoint.agent?

    Ai::Routes.servable_by?(feature, self)
  end

  # The prices set for this model, as RubyLLM's Configuration#price takes them.
  def prices = PRICES.filter_map { |kind, column| [ kind, public_send(column).to_f ] unless public_send(column).nil? }.to_h

  def to_config(endpoint)
    Ai::Config::Model.new(endpoint:, name:, capabilities:, context_window:, max_output_tokens:, batch_size:,
                          embedding_dimensions:, ocr_prompt:, prices:, search_threshold: search_threshold.to_f)
  end

  private
    def capabilities_known
      unknown = capabilities - Ai::Config::Model::CAPABILITIES
      errors.add(:capabilities, :inclusion, value: unknown.join(", ")) if unknown.any?
    end
end
