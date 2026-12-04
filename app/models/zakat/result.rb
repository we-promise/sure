# The outcome of one zakat calculation. Plain data: the page, the JSON API
# and the assistant all read the same object.
Zakat::Result = Data.define(
  :profile, :currency, :as_of, :status, :assessment_date,
  :line_items, :zakatable_wealth, :gross_assets, :deductions,
  :nisab, :rate, :zakat_due, :paid_toward_due, :outstanding,
  :projected_zakat, :paid_in_current_hawl,
  :current_hawl, :last_completed_hawl, :hawls, :events,
  :missed_years, :monthly, :series, :history_starts_on, :syncing, :warnings
) do
  # status: :no_accounts, :no_prices, :below_nisab, :hawl_in_progress, :due, :paid
  def due? = status == :due

  def days_until_due
    return nil unless current_hawl

    (current_hawl.due_on - as_of).to_i
  end

  def missed_outstanding
    missed_years.sum { |y| y[:outstanding] }
  end

  def counted_items
    line_items.select(&:counted?)
  end

  # Per-account zakatable amounts, used to explain what changed between visits.
  def line_totals
    line_items.to_h { |item| [ item.account_id, item.zakatable.to_f ] }
  end

  def headline_amount
    due? ? outstanding : projected_zakat
  end

  def as_json(options = {})
    detail = options.fetch(:detail, true)
    payload = {
      currency: currency,
      as_of: as_of,
      status: status,
      madhab: profile.madhab,
      madhab_label: profile.label,
      assessment_date: assessment_date,
      zakatable_wealth: zakatable_wealth.to_f,
      gross_assets: gross_assets.to_f,
      deductions: deductions.to_f,
      rate: rate.to_f,
      nisab: nisab && {
        value: nisab.value.round(2).to_f, metal: nisab.metal, grams: nisab.grams.to_f,
        price_per_gram: nisab.price_per_gram.round(4).to_f, source: nisab.source, priced_on: nisab.priced_on, stale: nisab.stale?
      },
      zakat_due: zakat_due.to_f,
      paid_toward_due: paid_toward_due.to_f,
      outstanding: outstanding.to_f,
      projected_zakat: projected_zakat.to_f,
      paid_in_current_hawl: paid_in_current_hawl.to_f,
      current_hawl: hawl_json(current_hawl),
      last_completed_hawl: hawl_json(last_completed_hawl),
      days_until_due: days_until_due,
      missed_years: missed_years.map { |y| y.transform_values { |v| v.is_a?(BigDecimal) ? v.to_f : v } },
      history_starts_on: history_starts_on,
      syncing: syncing,
      warnings: warnings
    }
    return payload unless detail

    payload.merge(
      profile: profile.as_json,
      line_items: line_items.map(&:as_json),
      events: events.map { |e| { date: e.date, kind: e.kind, wealth: e.wealth.round(2).to_f, nisab: e.nisab.round(2).to_f } },
      monthly: monthly.map { |m| m.transform_values { |v| v.is_a?(BigDecimal) ? v.to_f : v } }
    )
  end

  private
    def hawl_json(hawl)
      hawl && { started_on: hawl.started_on, due_on: hawl.due_on, status: hawl.status }
    end
end
