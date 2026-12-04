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
  # method reads (Zakah::Calculator.required_fields), and only those. amount_gaps says which reasons are behind
  # each amount, by field; a breakdown built elsewhere may leave it empty.
  Breakdown = Data.define(:lines, :zakatable_total, :eligible_debt, :surplus_assets,
                          :earned_interest, :interest_owed, :gaps, :amount_gaps) do
    def initialize(amount_gaps: {}, **) = super

    def asset_lines = lines.reject { |line| line.treatment == :debt }
    def debt_lines = lines.select { |line| line.treatment == :debt }
    def surplus_lines = lines.select(&:surplus?)

    # Why zakatable_total is unknown.
    def total_gaps = amount_gaps.fetch(:zakatable_total) { gaps }

    # Why eligible_debt is unknown.
    def debt_gaps = amount_gaps.fetch(:eligible_debt) { gaps }

    # What step 3 lists: the ticked debts, and each overdrawn asset as the
    # amount it owes. For display only: eligible_debt already counts them.
    def owed_lines
      debt_lines + lines.select(&:overdrawn?).map { |line| line.with(value: -line.value, ruling_key: nil, treatment: :overdrawn) }
    end

    # How many lines wait for an answer only the user can give.
    def lines_missing(reason) = lines.count { |line| line.gaps.any? { |gap| gap.reason == reason } }
  end

  # One ticked account on the date.
  # - value: Money in the family currency, nil when it can't be valued: what
  #   a zakatable asset adds (only its cash under :cash_only), the market value
  #   of any other asset, the amount owed on a debt.
  # - ruling_key indexes the madhab's asset rulings (Zakah::Madhabs::Islamweb#assets);
  #   treatment is that ruling's value, :debt for a liability, :overdrawn for an
  #   overdrawn asset in Breakdown#owed_lines, nil while unknown.
  # - history_starts_on: the date of the account's first balance row.
  Line = Data.define(:account, :value, :ruling_key, :gaps, :treatment, :debt_offset, :history_starts_on) do
    def counted? = Zakah::NetWealth::COUNTED.include?(treatment)
    # An unknown treatment might count, so its gaps leave the total unknown.
    def bears_on_total? = !treatment.in?(%i[exempt debt])
    # Personal need and untagged assets are never set against debt.
    def surplus? = treatment == :exempt && debt_offset == "surplus"
    # An asset that counts, or might, and is below zero owes that much.
    def overdrawn? = bears_on_total? && value&.negative?
    # One whose value is unknown might be overdrawn.
    def may_be_overdrawn? = bears_on_total? && value.nil?
  end

  attr_reader :user, :rules

  # rules: the madhab to apply; the user's own by default.
  def initialize(user, rules: nil)
    @user = user
    @rules = rules || Zakah::Madhab.for(user.zakah_setting&.madhab || ZakahSetting.column_defaults.fetch("madhab"))
    @prepared_histories = {}
  end

  def on(date) = between(date, date).fetch(date)

  def rate_windows_on(date)
    _, history = (@prepared_histories[[ date, date ]] ||= build_history(date, date))
    history.rate_windows
  end

  # One Breakdown per day, days with no data included, for walks over the hawl.
  def between(from, to)
    # Reuse what the import check prepared while keeping later valuations fresh.
    base_lines, history, chosen = @prepared_histories.delete([ from, to ]) || build_history(from, to)
    method = rules.debts.value.fetch(:method)
    (from..to).index_with { |date| breakdown_on(date, base_lines, history, method, chosen: chosen) }
  end

  private
    def build_history(from, to)
      settings = ZakahAccountSetting.accessible_for(user).visible.merge(Account.alphabetically)
                                    .preload(account: :accountable).to_a
      assets = rules.assets
      base_lines = settings.select(&:included).map { |setting| build_line(setting, assets) }
      cash_only_ids = base_lines.filter_map { |line| line.account.id if line.treatment == :cash_only }.to_set
      history = Zakah::NetWealth::History.new(base_lines.map(&:account), from: from, to: to,
                                             currency: currency, cash_only_ids: cash_only_ids)
      [ base_lines, history, settings.any? ]
    end

    # A family saved before currencies were required has none: Family's own
    # fallback applies.
    def currency = user.family.primary_currency_code

    def zero = Money.new(0, currency)

    def breakdown_on(date, base_lines, history, method, chosen:)
      lines = base_lines.map { |line| line_on(date, line, history) }

      # An overdrawn asset is money owed: it joins the debts instead of
      # lowering the total. One whose value is unknown leaves the debt unknown.
      debt_lines = lines.select { |line| line.treatment == :debt }
      debt_gaps = (debt_lines + lines.select(&:may_be_overdrawn?)).flat_map(&:gaps).uniq
      eligible_debt = known_sum(debt_gaps, debt_lines.map(&:value) + lines.select(&:overdrawn?).map { |line| -line.value })

      lines = ask_for_debt_offsets(lines, eligible_debt, method)
      surplus_lines = lines.select(&:surplus?)
      surplus_gaps = (surplus_lines.flat_map(&:gaps) +
                      lines.flat_map { |line| line.gaps.select { |gap| gap.reason == :missing_debt_offset } }).uniq
      surplus_assets = known_sum(surplus_gaps, surplus_lines.map(&:value))

      total_gaps = ((chosen ? [] : [ NO_ACCOUNTS_CHOSEN ]) + lines.select(&:bears_on_total?).flat_map(&:gaps)).uniq
      zakatable_total = known_sum(total_gaps, lines.select(&:counted?).map(&:value))

      amount_gaps = { zakatable_total: total_gaps, eligible_debt: debt_gaps, surplus_assets: surplus_gaps }
      required = Zakah::Calculator.required_fields(method, eligible_debt: eligible_debt)
      Breakdown.new(lines: lines, zakatable_total: zakatable_total, eligible_debt: eligible_debt,
                    surplus_assets: surplus_assets, earned_interest: nil, interest_owed: nil,
                    gaps: amount_gaps.slice(*required).values.flatten.uniq, amount_gaps: amount_gaps)
    end

    # Whether an exempt asset is surplus matters only when debt is set against
    # surplus first and there is, or may be, debt to set against it.
    def ask_for_debt_offsets(lines, eligible_debt, method)
      return lines unless method == :surplus_first && (eligible_debt.nil? || eligible_debt.positive?)

      lines.map do |line|
        next line unless line.treatment == :exempt && line.debt_offset.nil?

        line.with(gaps: line.gaps + [ Zakah::Gap.new(reason: :missing_debt_offset, subject: line.account) ])
      end
    end

    def build_line(setting, assets)
      account = setting.account
      if account.liability?
        Line.new(account: account, value: nil, ruling_key: nil, treatment: :debt,
                 debt_offset: nil, history_starts_on: nil, gaps: [])
      else
        key = Zakah::Classification.ruling_key(account, setting.asset_kind)
        treatment = key && assets.fetch(key).value
        Line.new(account: account, value: nil, ruling_key: key, treatment: treatment,
                 debt_offset: setting.debt_offset, history_starts_on: nil, gaps: ruling_gaps(account, setting, treatment))
      end
    end

    def line_on(date, line, history)
      account = line.account
      value, gaps = value_on(date, account, history, cash_only: line.treatment == :cash_only)
      line.with(value: value, history_starts_on: history.first_row(account)&.date, gaps: gaps + line.gaps)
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
