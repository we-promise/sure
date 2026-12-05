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

  # How far through the current year we are; nil when there is no running year.
  def hawl_progress
    return unless result.status == :hawl_running && result.hawl_start && result.hawl_end && result.as_of

    total = (result.hawl_end - result.hawl_start).to_f
    return unless total.positive?

    ((result.as_of - result.hawl_start) / total * 100).round.clamp(0, 100)
  end

  def nisab_gap
    return nil unless result.status == :below_nisab && result.nisab&.amount

    gap = result.nisab.amount.amount - result.base.amount
    Money.new(gap, result.base.currency) if gap.positive?
  end
end
