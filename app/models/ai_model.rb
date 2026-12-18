# A model on an endpoint: what it can do, its budgets, and the prices that replace RubyLLM's
# registry prices for it (per million tokens; blank keeps the registry's).
class AiModel < ApplicationRecord
  PRICES = { input: :input_cost_per_mtok, output: :output_cost_per_mtok,
             cache_read: :cache_read_cost_per_mtok, cache_write: :cache_write_cost_per_mtok }.freeze
  include AiModelFacts

  belongs_to :ai_endpoint
  has_many :ai_routes, dependent: :destroy
  has_many :ai_family_route_entries, dependent: :destroy

  validates :name, presence: true, uniqueness: { scope: :ai_endpoint_id }
  validates :batch_size, numericality: { only_integer: true, in: 1..Ai::Config::MAX_INTEGER }
  validates :context_window, :max_output_tokens, :embedding_dimensions,
            numericality: { only_integer: true, in: 1..Ai::Config::MAX_INTEGER }, allow_nil: true
  validates :ocr_prompt, inclusion: { in: Ai::Config::Model::OCR_PROMPTS }, allow_nil: true
  validates :search_threshold, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }

  after_commit { Ai::Config.expire }

  # The columns a structure's model entry (Ai::Config::Structure, a preset) sets.
  def self.attributes_from(entry)
    prices = entry["prices"].to_h
    entry.except("prices").merge(PRICES.to_h { |kind, column| [ column.to_s, prices[kind.to_s] ] })
  end

  # Whether a spending limit can count this model's spend: a price of its own, else RubyLLM's.
  def priced?
    return true if [ input_cost_per_mtok, output_cost_per_mtok ].any?
    return false unless ai_endpoint

    Ai::Config::Model.new(endpoint: ai_endpoint.to_config, name:).rate(:input).present?
  end

  # Whether a list for `feature` may hold this model. An agent answers chat only.
  def serves?(feature)
    ai_endpoint.agent? ? feature.to_s == "chat" : Ai::Routes.servable_by?(feature, self)
  end

  def to_config(endpoint)
    Ai::Config::Model.new(endpoint:, name:, capabilities:, context_window:, max_output_tokens:, batch_size:,
                          embedding_dimensions:, ocr_prompt:, prices:, search_threshold: search_threshold.to_f)
  end
end
