# What AiModel and AiFamilyModel both hold: capabilities, and prices per million tokens in the
# columns their PRICES names.
module AiModelFacts
  extend ActiveSupport::Concern

  # The most a decimal(12, 6) price column holds, in whole dollars.
  MAX_PRICE = 999_999

  included do
    validates(*self::PRICES.values, numericality: { in: 0..MAX_PRICE }, allow_nil: true)
    validate :capabilities_known
  end

  def capable?(*needed) = needed.flatten.all? { capabilities.include?(_1.to_s) }

  # The prices set for this model, by kind (Ai::Config::Model::PRICE_KINDS).
  def prices = self.class::PRICES.transform_values { self[_1]&.to_f }.compact

  private
    def capabilities_known
      unknown = capabilities - Ai::Config::Model::CAPABILITIES
      errors.add(:capabilities, :inclusion, value: unknown.join(", ")) if unknown.any?
    end
end
