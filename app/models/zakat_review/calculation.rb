require "bigdecimal"

class ZakatReview::Calculation
  RATE = BigDecimal("0.025")
  GOLD_NISAB = 85
  SILVER_NISAB = 600
  POOLED = %w[cash rent gold trade].freeze
  SECTIONS = (POOLED + %w[silver home rental]).freeze

  attr_reader :amounts, :due, :gold_threshold, :pool, :silver_weight

  # The caller verifies ownership, coverage and hawl before displaying a total.
  # Each pair holds the owned value and the part with a completed hawl.
  def initialize(values:, gold_price:, silver_weight:)
    @gold_threshold = gold_price * GOLD_NISAB
    @silver_weight = silver_weight
    @amounts = values
    @pool = POOLED.sum { |section| values.fetch(section).first }
    @due = SECTIONS.to_h do |section|
      qualified = section == "silver" ? silver_weight >= SILVER_NISAB : pool >= gold_threshold
      [ section, qualified ? values.fetch(section).last * RATE : 0 ]
    end
  end

  def total
    due.values.sum
  end
end
