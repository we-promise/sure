class Zakat::ResultCardComponent < ApplicationComponent
  STATUS_TONES = {
    due: :warning, paid: :success, hawl_running: :info, below_nisab: :neutral, needs_price: :error
  }.freeze
  CONFIDENCE_TONES = { high: :success, medium: :warning, low: :error }.freeze

  attr_reader :result, :profile

  def initialize(result:, profile:)
    @result = result
    @profile = profile
  end

  def status_tone = STATUS_TONES.fetch(result.status, :neutral)
  def confidence_tone = CONFIDENCE_TONES.fetch(result.confidence, :neutral)

  def headline_key
    case result.status
    when :due, :paid then "due"
    when :hawl_running then "running"
    when :needs_price then "needs_price"
    else "below"
    end
  end

  def show_advance?
    result.madhab == :shafii && result.zakat_advance.amount.positive?
  end

  def show_payments?
    result.paid_total.amount.positive?
  end

  def nisab_gap
    return nil unless result.status == :below_nisab && result.nisab&.amount

    gap = result.nisab.amount.amount - result.base.amount
    Money.new(gap, result.base.currency) if gap.positive?
  end
end
