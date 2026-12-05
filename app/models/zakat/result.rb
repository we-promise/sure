# The contract between Zakat::Calculator and the Zakat page. The UI is built
# against Result.sample until the calculator returns real data.
Zakat::Result = Data.define(
  :status,          # :below_nisab | :hawl_running | :due | :paid | :needs_price | :needs_setup
  :madhab,          # :shafii | :hanafi
  :as_of,
  :rate,            # BigDecimal, 0.025 or 0.02577
  :hawl_start, :hawl_end, :days_remaining,
  :nisab,           # Nisab
  :base,            # Money, zakatable base on the as_of date
  :hawl_base,       # Money, the base the amount is worked out on (year end, or the year's lowest under Shafi'i)
  :zakat_due,       # Money
  :zakat_advance,   # Money, optional early payment (always zero under Hanafi)
  :paid_total,      # Money
  :remaining,       # Money
  :lines,           # [Line] assets
  :deductions,      # [Line] debts; informational under Shafi'i
  :warnings,        # [Warning]
  :confidence,      # :high | :medium | :low
  :series,          # [Point] weekly samples for the hawl chart
  :monthly          # [Month] month-end estimates for the last 12 months
)

class Zakat::Result
  Nisab = Data.define(:amount, :standard, :grams, :price_per_gram, :price_date, :price_source, :rule_id)
  Line = Data.define(:account_id, :account_name, :category, :value, :zakatable_pct,
                           :ownership_pct, :zakatable, :counted, :rule_id, :note)
  Warning = Data.define(:code, :rule_id, :account_id)
  Point = Data.define(:date, :base, :nisab)
  Month = Data.define(:month, :base, :estimated_zakat, :above_nisab, :balance_history_available)

  def due? = status == :due
  def running? = status == :hawl_running

  def rules
    ids = [ nisab&.rule_id, *lines.map(&:rule_id), *deductions.map(&:rule_id), *warnings.map(&:rule_id) ]
    ids.compact.uniq.map { |id| Zakat::Rules.find(id) }
  end

  def self.sample(madhab: :shafii, currency: "JOD")
    money = ->(amount) { Money.new(amount, currency) }
    as_of = Date.current
    hanafi = madhab.to_s == "hanafi"

    lines = [
      Line.new(account_id: nil, account_name: "Salary account", category: "cash", value: money.(12_000),
               zakatable_pct: 100, ownership_pct: 100, zakatable: money.(12_000), counted: true, rule_id: "R8", note: nil),
      Line.new(account_id: nil, account_name: "Joint savings", category: "cash", value: money.(8_000),
               zakatable_pct: 100, ownership_pct: 50, zakatable: money.(4_000), counted: true, rule_id: "R8", note: nil),
      Line.new(account_id: nil, account_name: "Long-term shares", category: "investment_long_term", value: money.(10_000),
               zakatable_pct: 25, ownership_pct: 100, zakatable: money.(2_500), counted: true, rule_id: "R13", note: nil),
      Line.new(account_id: nil, account_name: "Wedding jewelry (100 g, 21k)", category: "gold_jewelry", value: money.(5_748.75),
               zakatable_pct: 100, ownership_pct: 100, zakatable: money.(hanafi ? 5_748.75 : 0), counted: hanafi,
               rule_id: "R10", note: hanafi ? nil : "Not zakatable under the Shafi'i preset"),
      Line.new(account_id: nil, account_name: "Family home", category: "residence", value: money.(120_000),
               zakatable_pct: 0, ownership_pct: 100, zakatable: money.(0), counted: false, rule_id: "R16", note: nil)
    ]

    deductions = [
      Line.new(account_id: nil, account_name: "Credit card", category: "debt_current", value: money.(1_500),
               zakatable_pct: 100, ownership_pct: 100, zakatable: money.(hanafi ? 1_500 : 0), counted: hanafi,
               rule_id: hanafi ? "R20" : "R21", note: nil),
      Line.new(account_id: nil, account_name: "Mortgage", category: "debt_long_term", value: money.(90_000),
               zakatable_pct: 100, ownership_pct: 100, zakatable: money.(hanafi ? 450 : 0), counted: hanafi,
               rule_id: hanafi ? "R20" : "R21", note: hanafi ? "Current instalment only" : nil)
    ]

    assets = lines.sum { |l| l.zakatable.amount }
    debts = deductions.sum { |d| d.zakatable.amount }
    base = [ assets - debts, 0 ].max
    rate = BigDecimal("0.025")
    min_base = hanafi ? base : BigDecimal("15000")
    due = (min_base * rate).round(2)
    advance = hanafi ? 0 : ((base - min_base) * rate).round(2)

    new(
      status: :due, madhab: madhab.to_sym, as_of: as_of, rate: rate,
      hawl_start: as_of - 354, hawl_end: as_of, days_remaining: 0,
      nisab: Nisab.new(amount: money.(5_584.5), standard: "gold", grams: 85, price_per_gram: money.(65.7),
                       price_date: as_of, price_source: "yahoo_finance", rule_id: "R1"),
      base: money.(base), hawl_base: money.(min_base), zakat_due: money.(due), zakat_advance: money.(advance),
      paid_total: money.(100), remaining: money.(due - 100),
      lines: lines, deductions: deductions,
      warnings: [ Warning.new(code: :missing_installment, rule_id: "R20", account_id: nil) ],
      confidence: :medium,
      series: (0..50).map { |w| Point.new(date: as_of - 354 + w * 7, base: money.(15_000 + w * 80), nisab: money.(5_584.5)) },
      monthly: (0..11).map do |m|
        month_base = 15_000 + m * 350
        Month.new(month: (as_of << (11 - m)).end_of_month, base: money.(month_base),
                  estimated_zakat: money.((month_base * rate).round(2)), above_nisab: true,
                  balance_history_available: true)
      end
    )
  end
end
