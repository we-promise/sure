# Gold or silver the user owns, entered by weight on the zakat page.
#
# purity is the share of pure metal (24k gold = 0.999, 21k = 0.875, sterling
# silver = 0.925). Its value on a day is grams x purity x the price per gram of
# pure metal on or before that day. Bars and coins held as savings
# ("investment") always count in full; jewelry ("jewelry") follows the
# madhab's jewelry ruling, exactly like a jewelry account.
class ZakatMetalHolding < ApplicationRecord
  METALS = %w[gold silver].freeze
  PURPOSES = %w[investment jewelry].freeze

  # [label key, purity]. Gold by karat, silver by fineness.
  PURITIES = {
    "gold" => { "k24" => "0.999", "k22" => "0.9167", "k21" => "0.875", "k18" => "0.75", "k14" => "0.5833" },
    "silver" => { "s999" => "0.999", "s958" => "0.958", "s925" => "0.925", "s900" => "0.9", "s800" => "0.8" }
  }.transform_values { |options| options.transform_values { |value| BigDecimal(value) } }.freeze

  belongs_to :user

  # Form-only: the purity option picked in the form ("k21", "s925").
  attr_accessor :purity_option

  validates :metal, inclusion: { in: METALS }
  validates :purpose, inclusion: { in: PURPOSES }
  validates :grams, numericality: { greater_than: 0, less_than: 100_000_000 }
  validates :purity, numericality: { greater_than: 0, less_than_or_equal_to: 1 }
  validates :name, length: { maximum: 120 }
  validate :acquired_on_not_in_future

  scope :ordered, -> { order(:metal, :created_at) }

  def jewelry? = purpose == "jewelry"

  # The account treatment it is weighed as (see Zakat::AccountTreatment).
  def treatment = jewelry? ? "jewelry" : "investment_gold"

  def pure_grams = grams * purity

  def owned_on?(date) = acquired_on.nil? || acquired_on <= date

  def purity_label
    if metal == "gold"
      "#{(purity * 24).round}k"
    else
      (purity * 1000).round.to_s
    end
  end

  def label
    name.presence || "#{metal.capitalize} · #{grams.to_s('F').sub(/\.0\z/, '')} g · #{purity_label}"
  end

  private
    def acquired_on_not_in_future
      errors.add(:acquired_on, :invalid) if acquired_on && acquired_on > Date.current
    end
end
