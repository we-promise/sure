class Zakat::ResultCardComponent < ApplicationComponent
  STATUS_VARIANTS = {
    below_nisab:  { tone: :neutral, icon: "minus-circle" },
    hawl_running: { tone: :info,    icon: "clock" },
    due:          { tone: :warning, icon: "coins" },
    paid:         { tone: :success, icon: "circle-check" },
    needs_price:  { tone: :warning, icon: "triangle-alert" },
    needs_setup:  { tone: :info,    icon: "settings" }
  }.freeze

  CONFIDENCE_VARIANTS = {
    high:   { tone: :success, icon: "shield-check" },
    medium: { tone: :warning, icon: "shield-alert" },
    low:    { tone: :error,   icon: "triangle-alert" }
  }.freeze

  attr_reader :result, :profile

  def initialize(result:, profile: nil)
    @result = result
    @profile = profile
  end

  def status_variant
    STATUS_VARIANTS.fetch(result.status, STATUS_VARIANTS[:below_nisab])
  end

  def status_label
    I18n.t("zakat.show.statuses.#{result.status}", default: result.status.to_s.humanize)
  end

  def confidence_variant
    CONFIDENCE_VARIANTS.fetch(result.confidence, CONFIDENCE_VARIANTS[:medium])
  end

  def confidence_label
    I18n.t("zakat.show.confidence.#{result.confidence}", default: result.confidence.to_s.humanize)
  end

  def show_advance?
    result.madhab.to_sym == :shafii && result.zakat_advance.amount.positive?
  end

  def show_payments_breakdown?
    result.paid_total.amount.positive? || result.zakat_due.amount.positive?
  end

  def needs_price?
    result.status == :needs_price
  end

  def show_reminder?
    (result.due? && result.remaining.amount.positive?) ||
      (result.running? && result.days_remaining.present? && result.days_remaining <= 30)
  end

  def reminder_message
    if result.due? && result.remaining.amount.positive?
      I18n.t("zakat.show.reminder.due", remaining: result.remaining.format)
    else
      I18n.t("zakat.show.reminder.upcoming", count: result.days_remaining)
    end
  end

  def hawl_date_range
    return nil unless result.hawl_start && result.hawl_end

    "#{helpers.format_date(result.hawl_start, :long)} – #{helpers.format_date(result.hawl_end, :long)}"
  end

  def rate_label
    pct = (result.rate.to_d * 100).round(3).to_s("F").sub(/\.?0+\z/, "")
    "#{pct}%"
  end

  def hawl_rule_id
    result.madhab.to_sym == :hanafi ? "R6" : "R7"
  end

  def rate_rule_id
    result.rate.to_d > BigDecimal("0.025") ? "R3" : "R2"
  end
end
