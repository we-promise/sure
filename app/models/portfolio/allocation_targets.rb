# A user's target mix for the portfolio: a weight per asset class, in
# percent, and one tolerance band, in percentage points, that applies to
# every class. Stored per user under `users.preferences`, because the
# statement the targets are compared against is built per user
# (InvestmentStatement#report_accounts).
#
# Only asset-class targets exist. The stored hash carries its grouping so
# another one can be added without changing the data already saved.
class Portfolio::AllocationTargets
  include ActiveModel::Validations

  GROUPING = "asset_class".freeze
  DEFAULT_BAND = 5
  MAX_BAND = 50

  PRESETS = {
    "balanced" => { "equity" => 60, "fixed_income" => 40 },
    "growth" => { "equity" => 80, "fixed_income" => 20 }
  }.freeze

  attr_reader :weights, :band

  validates :band, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_BAND }
  validate :weights_are_asset_classes, :weights_are_percentages, :weights_sum_to_100

  def self.for(user)
    stored = user.portfolio_allocation_targets || {}
    new(weights: stored["weights"] || {}, band: stored.fetch("band", DEFAULT_BAND))
  end

  def self.preset(name, band: DEFAULT_BAND)
    new(weights: PRESETS.fetch(name.to_s), band: band)
  end

  # Weights and band may arrive as form strings; anything that is not a
  # finite number ("Infinity" and "NaN" parse) is kept as nil so validation
  # refuses it. So is one far outside any weight's size or precision: "1e9999999"
  # is a short string, but adding it up or writing it out takes all its digits.
  def initialize(weights: {}, band: DEFAULT_BAND)
    @weights = weights.to_h.to_h { |asset_class, weight| [ asset_class.to_s, to_number(weight) ] }
    @band = to_number(band)
  end

  def grouping
    GROUPING
  end

  def set?
    weights.any?
  end

  def save_for(user)
    return false unless valid?

    user.update_portfolio_allocation_targets(to_h)
    true
  end

  def to_h
    { "grouping" => GROUPING, "band" => storable(band), "weights" => weights.transform_values { |weight| storable(weight) } }
  end

  private
    def to_number(value)
      number = value.is_a?(Numeric) ? value.to_d : BigDecimal(value.to_s, exception: false)
      number if number&.finite? && number.abs < 1_000_000 && number.scale <= 20
    end

    # Keep fractional values as decimal strings so JSON round trips preserve
    # the exact weights that passed the sum-to-100 validation.
    def storable(number)
      number == number.to_i ? number.to_i : number.to_s("F")
    end

    def weights_are_asset_classes
      (weights.keys - Security::ASSET_CLASSES).each do |asset_class|
        errors.add(:weights, :unknown_class, class_name: asset_class)
      end
    end

    def weights_are_percentages
      weights.each do |asset_class, weight|
        errors.add(:weights, :out_of_range, class_name: asset_class) unless weight&.between?(0, 100)
      end
    end

    def weights_sum_to_100
      return if weights.values.any?(&:nil?)

      total = weights.values.sum
      errors.add(:weights, :total, total: storable(total).to_s) unless total == 100
    end
end
