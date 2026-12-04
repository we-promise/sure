# Net zakatable wealth on a date, line by line, over the accounts one user
# ticked as theirs. Balances and rates are read in bulk and the days walked in
# memory, so a walk over a whole hawl costs the same few queries as one day.
class Zakah::NetWealth
  # The ruling values whose lines add to the zakatable total.
  COUNTED = %i[full_balance market_value cash_only].freeze
  # The user hasn't answered the accounts form, so there is no total to give:
  # zero would read as "below nisab".
  NO_ACCOUNTS_CHOSEN = Zakah::Gap.new(reason: :no_accounts_chosen)

  # Amounts are Money in the family currency, or nil when a gap leaves them
  # unknown. gaps holds the reasons behind the amounts the madhab's debt
  # method reads, and only those. amount_gaps says which reasons are behind
  # each amount, by field; a breakdown built elsewhere may leave it empty.
  Breakdown = Data.define(:lines, :zakatable_total, :eligible_debt, :surplus_assets,
                          :earned_interest, :interest_owed, :gaps, :amount_gaps) do
    def initialize(amount_gaps: {}, **) = super

    def asset_lines = lines.reject { |line| line.treatment == :debt }

    # Why zakatable_total is unknown.
    def total_gaps = amount_gaps.fetch(:zakatable_total) { gaps }

    # How many lines wait for an answer only the user can give.
    def lines_missing(reason) = lines.count { |line| line.gaps.any? { |gap| gap.reason == reason } }
  end

  # One ticked account on the date.
  # - value: Money in the family currency, nil when it can't be valued: what
  #   a zakatable asset adds (only its cash under :cash_only), the market value
  #   of any other asset, the amount owed on a debt.
  # - ruling_key indexes the madhab's asset rulings (Zakah::Madhabs::Islamweb#assets);
  #   treatment is that ruling's value, :debt for a liability, nil while unknown.
  # - history_starts_on: the date of the account's first balance row.
  Line = Data.define(:account, :value, :ruling_key, :gaps, :treatment, :debt_offset, :history_starts_on) do
    def counted? = Zakah::NetWealth::COUNTED.include?(treatment)
    # An unknown treatment might count, so its gaps leave the total unknown.
    def bears_on_total? = !treatment.in?(%i[exempt debt])
  end

  attr_reader :user, :rules

  # rules: the madhab to apply; the user's own by default.
  def initialize(user, rules: nil)
    @user = user
    @rules = rules || Zakah::Madhab.for(user.zakah_setting&.madhab || ZakahSetting.column_defaults.fetch("madhab"))
  end

  def on(date) = between(date, date).fetch(date)

  # One Breakdown per day, days with no data included, for walks over the hawl.
  def between(from, to)
    settings = ZakahAccountSetting.accessible_for(user).visible.merge(Account.alphabetically)
                                  .preload(account: :accountable).to_a
    # Debts are read once their rules are built.
    counted = settings.select(&:included).reject { |setting| setting.account.liability? }
    history = Zakah::NetWealth::History.new(counted.map(&:account), from: from, to: to, currency: currency)
    (from..to).index_with { |date| breakdown_on(date, counted, history, chosen: settings.any?) }
  end

  private
    # A family saved before currencies were required has none: Family's own
    # fallback applies.
    def currency = user.family.primary_currency_code

    def zero = Money.new(0, currency)

    def breakdown_on(date, settings, history, chosen:)
      lines = settings.map { |setting| line_on(date, setting, history) }
      total_gaps = ((chosen ? [] : [ NO_ACCOUNTS_CHOSEN ]) + lines.select(&:bears_on_total?).flat_map(&:gaps)).uniq

      Breakdown.new(lines: lines, zakatable_total: known_sum(total_gaps, lines.select(&:counted?).map(&:value)),
                    eligible_debt: nil, surplus_assets: nil, earned_interest: nil, interest_owed: nil,
                    gaps: (total_gaps + [ Zakah::Gap::NOT_BUILT ]).uniq, amount_gaps: { zakatable_total: total_gaps })
    end

    def line_on(date, setting, history)
      account = setting.account
      key = Zakah::Classification.ruling_key(account, setting.asset_kind)
      treatment = key && rules.assets.fetch(key).value
      value, gaps = value_on(date, account, history, cash_only: treatment == :cash_only)
      Line.new(account: account, value: value, ruling_key: key, treatment: treatment,
               debt_offset: setting.debt_offset, history_starts_on: history.first_row(account)&.date,
               gaps: gaps + ruling_gaps(account, setting, treatment))
    end

    # Reasons the ruling itself leaves the line unknown. The value is still
    # shown, so the user sees what is at stake.
    def ruling_gaps(account, setting, treatment)
      reason =
        case treatment
        when nil then setting.asset_kind.nil? ? :missing_asset_kind : :unclassified_asset
        when :review then :needs_review
        when :pure_gold_weight then :needs_gold_weight
        when *COUNTED, :exempt then nil
        else raise ArgumentError, "unknown asset treatment: #{treatment.inspect}"
        end
      reason ? [ Zakah::Gap.new(reason: reason, subject: account) ] : []
    end

    # The account's value on the date in the family currency, and the reasons
    # it can't be known. Under :cash_only that is the cash part alone.
    def value_on(date, account, history, cash_only: false)
      source = Family.normalize_currency_code(account.currency)
      return [ nil, [ Zakah::Gap.new(reason: :unsupported_currency, subject: account) ] ] if source.nil?

      row = history.row_on(account, date)
      return before_history(account, history) if row.nil?

      gaps = unconverted_record_gaps(account, date, history) + unconverted_holding_gaps(account, source, row, history)
      gaps << Zakah::Gap.new(reason: :negative_cash, subject: account, on: row.date) if cash_only && row.cash.negative?
      return [ nil, gaps.uniq ] if gaps.any?

      parts = cash_only ? [ Money.new(row.cash, source), *cash_holdings(account, row, history) ] : [ Money.new(row.total, source) ]
      [ parts.sum(zero) { |part| history.rates.exchange(part, to: currency, date: date) }, [] ]
    rescue Money::ConversionError
      [ nil, [ Zakah::Gap.new(reason: :missing_fx_rate, subject: account, on: date) ] ]
    end

    # Cash an investment account keeps as holdings of a cash security, such as
    # a foreign currency. The balance row counts it with the holdings, not the
    # cash, so adding it here counts it once.
    def cash_holdings(account, row, history)
      history.positions_on(account, row.date).select(&:cash).map { |position| Money.new(position.amount, position.currency) }
    end

    # Balance::SyncCache values a holding it has no rate for at 1:1 inside the
    # balance row. A holding in another currency (or one the app doesn't know)
    # with no stored rate on the row's date means the row can't be trusted.
    def unconverted_holding_gaps(account, source, row, history)
      unconverted = history.positions_on(account, row.date).any? do |position|
        position.currency.nil? ||
          (position.currency != source && history.rates.find_or_fetch_rate(from: position.currency, to: source, date: row.date).nil?)
      end
      unconverted ? [ Zakah::Gap.new(reason: :missing_fx_rate, subject: account, on: row.date) ] : []
    end

    # Sync left out a record it couldn't convert, so from that record's date
    # on the rows can't be trusted.
    def unconverted_record_gaps(account, date, history)
      since = history.unconverted_since(account)
      since && since <= date ? [ Zakah::Gap.new(reason: :missing_fx_rate, subject: account, on: since) ] : []
    end

    # Before its first balance row an account is worth nothing only if its
    # history starts from a recorded nothing; otherwise the earlier balance
    # is unknown.
    def before_history(account, history)
      first = history.first_row(account)
      if first.nil?
        [ nil, [ Zakah::Gap.new(reason: :no_balance_history, subject: account) ] ]
      elsif first.start_total&.zero?
        [ zero, [] ]
      else
        [ nil, [ Zakah::Gap.new(reason: :before_history, subject: account, on: first.date) ] ]
      end
    end

    # The sum of the positive amounts, or nil when a gap leaves it unknown.
    # A value is nil only on a line with a gap, so it is never summed.
    def known_sum(gaps, amounts)
      gaps.empty? ? amounts.sum(zero) { |amount| [ amount, zero ].max } : nil
    end
end
