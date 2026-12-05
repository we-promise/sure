module ZakatHelper
  CHART_POINTS = 420

  STATUS_TONES = {
    due: :warning,
    paid: :success,
    hawl_in_progress: :info,
    below_nisab: :neutral,
    no_prices: :warning,
    no_accounts: :neutral
  }.freeze

  def zakat_money(amount, currency)
    return "—" if amount.nil?

    format_money(Money.new(amount, currency))
  end

  def zakat_status_tone(status)
    STATUS_TONES.fetch(status.to_sym, :neutral)
  end

  PRICE_KIND_TONES = { live: :success, cached: :warning, historical: :info, manual: :neutral }.freeze

  def zakat_price_kind_tone(kind)
    PRICE_KIND_TONES.fetch(kind&.to_sym, :neutral)
  end

  def zakat_percent(fraction)
    number_to_percentage(fraction.to_d * 100, precision: 0, strip_insignificant_zeros: true)
  end

  def zakat_hijri(date)
    return "" if date.nil?

    Zakat::Hijri.from_date(date).label
  end

  # The wealth and nisab series thinned to a size a chart can draw, always
  # keeping the hawl start, the due date and the last day.
  def zakat_chart_series(result)
    series = result.series
    return [] if series.empty?

    keep = [ result.current_hawl&.started_on, result.current_hawl&.due_on, result.last_completed_hawl&.started_on,
             result.last_completed_hawl&.due_on, series.last[:date] ].compact.to_set
    step = [ (series.size / CHART_POINTS.to_f).ceil, 1 ].max

    series.each_with_index.filter_map do |point, index|
      next unless (index % step).zero? || keep.include?(point[:date])

      { date: point[:date].iso8601, wealth: point[:wealth].to_f, nisab: point[:nisab]&.to_f }
    end
  end

  def zakat_hawl_markers(result)
    hawl = result.last_completed_hawl || result.current_hawl
    return {} unless hawl

    { start: hawl.started_on.iso8601, due: hawl.due_on.iso8601 }
  end

  def zakat_rule_link(rule_id)
    link_to rule_id, rules_zakat_path(anchor: "rule-#{rule_id}"), class: "font-mono text-xs text-secondary hover:text-primary underline-offset-2 hover:underline"
  end

  # Existing users get the Contemporary profile without having chosen it, and
  # new users who skip setup get it as a fallback; the page says so.
  def zakat_default_profile_notice?
    record = ZakatProfile.find_by(user: Current.user)
    record.nil? || !record.explicit_choice?
  end
end
