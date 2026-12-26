# frozen_string_literal: true

# Shared plumbing for the portfolio tools. Every figure comes from
# InvestmentStatement for the calling user, which scopes accounts with
# Account.included_in_finances_for(user) -- the same accounts, and so the same
# numbers, the portfolio page shows that user.
#
# Periods are the presets in PERIOD_KEYS, or an explicit start_date/end_date.
# They are the period picker's, less those of a day or a week and the ten-year
# one. The two month presets follow the family's custom month start, as the
# picker's do. "all_time" starts where the history does (#measured_period),
# because the picker's range reads Current.family, which a tool call (a job, or
# an MCP request) does not set.
module Assistant::Function::PortfolioSupport
  PERIOD_KEYS = %w[current_month last_month last_30_days last_90_days current_year last_365_days last_5_years all_time].freeze
  DEFAULT_PERIOD_KEY = "current_year"
  DATE_FORMAT = /\A\d{4}-\d{2}-\d{2}\z/

  private
    # One tool object serves a whole chat turn, so each call starts from what is
    # stored now, not from what an earlier call read.
    def forget_previous_call
      @investment_statement = @return_scopes = @history_starts = nil
    end

    def period_properties
      {
        period: {
          type: "string",
          enum: PERIOD_KEYS,
          description: "Preset period (default #{DEFAULT_PERIOD_KEY}). Ignored when start_date and end_date are given."
        },
        start_date: { type: "string", description: "Custom period start (YYYY-MM-DD); needs end_date" },
        end_date: { type: "string", description: "Custom period end (YYYY-MM-DD); needs start_date" }
      }
    end

    # A Period, or an error hash the caller returns as is. A malformed or
    # half-given range fails loudly: silently falling back to the default
    # would present one period's figures as another's.
    def resolve_period(params)
      start_raw, end_raw = params.values_at("start_date", "end_date")

      # A blank string is a date the caller got wrong; null is one not given.
      unless start_raw.nil? && end_raw.nil?
        return portfolio_error("invalid_date", "Give both start_date and end_date, in YYYY-MM-DD format, or leave both out to use period.") if start_raw.blank? || end_raw.blank?

        # Date.iso8601 alone reads "2026-06" as the first of June.
        raise Date::Error unless [ start_raw, end_raw ].all? { |raw| raw.to_s.match?(DATE_FORMAT) }

        start_date = Date.iso8601(start_raw.to_s)
        end_date = Date.iso8601(end_raw.to_s)
        return portfolio_error("invalid_date", "start_date must be on or before end_date.") if start_date > end_date
        return portfolio_error("invalid_date", "start_date must not be in the future.") if start_date > Date.current

        return Period.custom(start_date: start_date, end_date: end_date)
      end

      key = params["period"].presence || DEFAULT_PERIOD_KEY
      return portfolio_error("invalid_period", "period must be one of: #{PERIOD_KEYS.join(", ")}.") unless key.in?(PERIOD_KEYS)

      case key
      when "current_month" then Period.current_month_for(family)
      when "last_month" then Period.last_month_for(family)
      when "all_time" then Period.new(key: key, start_date: Date.new(1), end_date: Date.current)
      else Period.from_key(key)
      end
    rescue Date::Error
      portfolio_error("invalid_date", "Dates must be valid and in YYYY-MM-DD format.")
    end

    # The part of `period` there is something to measure in: from the day the
    # first account's history starts, up to today, or to the last day one was
    # open when every account active in it has closed. nil when that leaves
    # nothing. The days outside it are not a return of zero but no record: they
    # would shrink or stretch every rate. A family's current month and a custom
    # range can both end in the future.
    def measured_period(period)
      end_date = [ period.end_date, Date.current ].min
      starts = history_starts_open_in(period).select { |_account_id, date| date <= end_date }
      return if starts.empty?

      start_date = [ period.start_date, starts.values.min ].max
      closings = (active_in(start_date, end_date).presence || starts.keys).map { |account_id| closing_dates[account_id] }
      end_date = [ end_date, closings.max ].min if closings.all?

      measured = Period.new(key: period.key, start_date: start_date, end_date: end_date)
      measured if history_in?(measured)
    end

    # Where history starts for each account still open in `period`. One closed
    # before it adds nothing to it, so it cannot say when it starts.
    def history_starts_open_in(period)
      history_starts.reject { |account_id, _| closing_dates[account_id]&.before?(period.start_date) }
    end

    # { account_id => the last day it counts } for the closed accounts.
    def closing_dates
      investment_statement.historical_scope.active_until_dates
    end

    # { account_id => date } for the accounts #performance measures: the first
    # transaction, trade or value other than zero the user recorded, else the
    # first balance that is not zero. An opening balance alone does not start an
    # account that has activity: set without a date it is put two years back, the
    # sync carries it forward from there, and nothing stored tells it from one
    # the user dated. Nothing dated after today has happened yet.
    def history_starts
      @history_starts ||= recorded_starts_and_first_balances
    end

    def recorded_starts_and_first_balances
      scope = investment_statement.historical_scope
      in_time = ->(account_id, date) { (cutoff = scope.active_until_dates[account_id]).nil? || date <= cutoff }

      recorded = recorded_entries(..Date.current).group(:account_id).minimum(:date).select(&in_time)
      held = Balance.joins(:account).where(account_id: scope.account_ids - recorded.keys, date: ..Date.current)
        .where("balances.currency = accounts.currency AND balances.end_balance <> 0")
        .group(:account_id).minimum(:date).select(&in_time)

      recorded.merge(held)
    end

    # Transactions, trades, and values other than zero the user recorded. Not the
    # anchors a sync writes, which an account that was never funded has too.
    def recorded_entries(dates)
      Entry.excluding_pending.where(account_id: investment_statement.historical_scope.account_ids, date: dates)
        .joins("LEFT JOIN valuations ON entries.entryable_type = 'Valuation' AND valuations.id = entries.entryable_id")
        .where("valuations.id IS NULL OR (valuations.kind = 'reconciliation' AND entries.amount <> 0)")
    end

    def investment_statement
      @investment_statement ||= InvestmentStatement.new(family, user: user)
    end

    # What return method each account's records support over the period, keyed
    # by account id, for the same accounts #performance measures.
    def return_scopes(period)
      @return_scopes ||= {}
      @return_scopes[[ period.start_date, period.end_date ]] ||= investment_statement.return_scopes(period: period)
    end

    # Whether any account in scope has a balance row in the period. The daily
    # rows exist for every calendar day of the period whatever the accounts
    # hold, so Portfolio::Performance#any? is true for an account with no
    # history at all, and its return chains to 0%. That is not a measured
    # portfolio, so the tools report it as unavailable.
    def history_in?(period)
      return_scopes(period).values.any? { |scope| scope.balance_days.positive? }
    end

    # The accounts that count toward the figures between the dates: one with a
    # recorded entry in them, or a value on some day of them, a balance that is
    # not zero or one carried in from before. Balances are read as Portfolio::DailyReturns
    # reads them: in the account's currency, and up to the day it closed.
    def active_in(start_date, end_date)
      ids = investment_statement.historical_scope.account_ids
      balances = Balance.joins(:account).where(account_id: ids).where("balances.currency = accounts.currency")
      first_value = balances.where(date: start_date..end_date).where.not(end_balance: 0).group(:account_id).minimum(:date)
      first_entry = recorded_entries(start_date..end_date).group(:account_id).minimum(:date)
      carried = balances.where(date: ...start_date).order(:account_id, date: :desc)
        .pluck(Arel.sql("DISTINCT ON (balances.account_id) balances.account_id"), :end_balance)
        .filter_map { |account_id, balance| [ account_id, start_date ] unless balance.zero? }.to_h

      first_value.merge(first_entry, carried) { |_account_id, one, other| [ one, other ].min }
        .filter_map { |account_id, date| account_id unless closing_dates[account_id]&.before?(date) }
    end

    def unavailable(period)
      { period: period_summary(period), available: false, message: unavailable_message(period) }
    end

    def unavailable_message(period)
      start = history_starts_open_in(period).values.min
      return "No investment or crypto account balances are recorded in this period for this user." if start.nil? || start <= period.end_date

      "The recorded history of this user's investment and crypto accounts, leaving out any closed before this period, " \
        "starts on #{start.iso8601}, after this period. " \
        "An account may have an opening balance dated earlier, but that date can be a default, so it is not measured."
    end

    def period_summary(period)
      { key: period.key, start_date: period.start_date, end_date: period.end_date }.compact
    end

    # A fraction (0.21) as a rounded number and a percentage string, or nil
    # when the model withheld the figure.
    def percent(fraction)
      return nil if fraction.nil?

      { value: fraction.to_d.round(6).to_f, formatted: "#{(fraction.to_d * 100).round(2).to_s("F")}%" }
    end

    def money(amount)
      return nil if amount.nil?

      money = amount.is_a?(Money) ? amount : Money.new(amount, family.currency)
      { amount: money.amount.round(money.currency.default_precision).to_f, formatted: money.format }
    end

    def portfolio_error(key, message)
      { error: key, message: message }
    end
end
