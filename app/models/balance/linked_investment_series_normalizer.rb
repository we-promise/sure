class Balance::LinkedInvestmentSeriesNormalizer
  attr_reader :account, :series, :view

  class << self
    def aggregate_accounts(accounts:, currency:, period:, favorable_direction:, interval: "1 day")
      aggregate_account_ids(
        account_ids: Array(accounts).map(&:id),
        currency: currency,
        period: period,
        favorable_direction: favorable_direction,
        interval: interval
      )
    end

    def aggregate_account_ids(account_ids:, currency:, period:, favorable_direction:, interval: "1 day")
      account_ids = Array(account_ids).compact
      series = Balance::ChartSeriesBuilder.new(
        account_ids: account_ids,
        currency: currency,
        period: period,
        favorable_direction: favorable_direction,
        interval: interval
      ).balance_series

      trim_to_supported_history(series, account_ids: account_ids)
    end

    # Drops the points before linked accounts in `account_ids` have real
    # history, so a series built from balances alone does not chart flat
    # zeros before a broker's first snapshot. A series the caller built itself
    # (with cut-off dates, or from holdings or gains) gets the same trim as
    # #aggregate_account_ids applies to its own.
    #
    # `history_start: :common` (the default) starts where every linked account
    # has history. `:earliest` starts where any linked account does, so a
    # broker's history survives a later broker being linked -- for a series
    # whose accounts did not all exist at once, such as one that keeps
    # disabled accounts up to their cut-off.
    #
    # `include_nav:` counts a broker's reported NAV as history. It supports a
    # series of total value only: before the provider's other data starts,
    # the cash and holdings split is unknown.
    def trim_to_supported_history(series, account_ids:, history_start: :common, include_nav: true)
      trim_before(series, supported_history_start_for(Array(account_ids).compact, history_start, include_nav: include_nav))
    end

    # Drops the points before `start_date`. The series comes back as it is when
    # there is nothing to drop, or nothing would be left.
    def trim_before(series, start_date)
      return series unless start_date.present?

      trimmed_values = series.values.select { |value| value.date >= start_date }
      return series if trimmed_values.blank? || trimmed_values.length == series.values.length

      Series.new(
        start_date: trimmed_values.first.date,
        end_date: series.end_date,
        interval: series.interval,
        values: flatten_first_trend(trimmed_values),
        favorable_direction: series.favorable_direction
      )
    end

    # The first point of a series has nothing before it to compare against --
    # the builders already emit it flat. After a trim the new first point
    # still carries the change against the point that was just removed, so a
    # tooltip would report a move out of history the chart no longer draws.
    def flatten_first_trend(values)
      first = values.first
      return values unless first&.trend

      flat = Series::Value.new(
        date: first.date,
        date_formatted: first.date_formatted,
        value: first.value,
        trend: Trend.new(
          current: first.value,
          previous: first.value,
          favorable_direction: first.trend.favorable_direction
        )
      )

      [ flat, *values.drop(1) ]
    end

    def supported_history_start_date(account, view: :balance)
      new(account: account, series: nil, view: view).supported_history_start_date
    end

    # The date #trim_to_supported_history trims to, or nil when it trims nothing.
    def supported_history_start_for(account_ids, history_start, include_nav: true)
      case history_start
      when :common then common_supported_history_start_date(account_ids, include_nav: include_nav)
      when :earliest then earliest_history_start_date(account_ids, include_nav: include_nav)
      else raise ArgumentError, "unknown history_start: #{history_start.inspect}"
      end
    end

    # { account_id => first day of the daily NAV its IBKR account reports }.
    # A broker's NAV is supported history even before its first imported
    # trade or cash row, such as for an account funded by a share transfer.
    # NAV in another currency than the account's has no balances to show.
    def provider_nav_start_dates(account_ids)
      return {} if account_ids.empty?

      IbkrAccount.joins(account_provider: :account)
        .where(account_providers: { account_id: account_ids })
        .where("UPPER(ibkr_accounts.currency) = UPPER(accounts.currency)")
        .where("ibkr_accounts.institution_metadata ->> 'equity_summary_from' IS NOT NULL")
        .pluck("account_providers.account_id", Arel.sql("ibkr_accounts.institution_metadata ->> 'equity_summary_from'"))
        .to_h { |account_id, date| [ account_id, date.to_date ] }
    end

    # { account_id => first day the materializer computes a balance for }: the
    # first entry (the opening anchor is one), or today without any, as
    # Balance::BaseCalculator#calculation_start_date has it. Before it, an
    # account's balances are the broker's NAV alone, with no cash and holdings
    # split, so a series of either starts there when the provider has nothing
    # earlier.
    def balance_split_start_dates(account_ids)
      return {} if account_ids.empty?

      first_entry_dates = Entry.where(account_id: account_ids).excluding_pending.group(:account_id).minimum(:date)
      account_ids.index_with { |account_id| [ first_entry_dates[account_id], Date.current ].compact.min }
    end

    # Posted transactions and trades. The ones without a source were imported
    # from a file or entered by hand.
    def activity_entries(entries)
      entries.excluding_pending.where.not(entryable_type: "Valuation")
    end

    private
      def common_supported_history_start_date(account_ids, include_nav: true)
        supported_history_start_by_account(account_ids, include_nav: include_nav).values.max
      end

      # Every account's own start: where its provider history begins, or,
      # for an account with none (a manual one, or one whose provider sends
      # only valuations), its first balance. Its balances are then its own
      # history, not zeros before a broker's first snapshot, and trimming to a
      # linked broker's start must not cut them out of a mixed series.
      def earliest_history_start_date(account_ids, include_nav: true)
        account_ids = Array(account_ids).compact
        supported = supported_history_start_by_account(account_ids, include_nav: include_nav)
        own_history_ids = account_ids - supported.keys
        own_starts = own_history_ids.empty? ? [] : Balance.where(account_id: own_history_ids).group(:account_id).minimum(:date).values

        (supported.values + own_starts).min
      end

      # { account_id => first supported date } for each account with provider
      # history; accounts without it are left out.
      def supported_history_start_by_account(account_ids, include_nav: true)
        account_ids = Array(account_ids).compact
        return {} if account_ids.empty?

        # One query for both: the first activity, and the provider's first.
        activity = activity_entries(Entry.where(account_id: account_ids)).group(:account_id)
          .pluck(:account_id, Arel.sql("MIN(entries.date)"), Arel.sql("MIN(entries.date) FILTER (WHERE entries.source IS NOT NULL)"))
        activity_dates = activity.to_h { |account_id, first_date, _provider_date| [ account_id, first_date ] }
        provider_activity_dates = activity.to_h { |account_id, _first_date, provider_date| [ account_id, provider_date ] }.compact

        stable_holding_dates = stable_provider_holding_start_dates(account_ids)
        if include_nav
          nav_dates = provider_nav_start_dates(account_ids)
        else
          without_other_history = account_ids - provider_activity_dates.keys - stable_holding_dates.keys
          split_dates = balance_split_start_dates(provider_nav_start_dates(without_other_history).keys)
        end

        account_ids.each_with_object({}) do |account_id, starts|
          provider_start = [ provider_activity_dates[account_id], stable_holding_dates[account_id], nav_dates&.dig(account_id), split_dates&.dig(account_id) ].compact.min
          starts[account_id] = [ provider_start, activity_dates[account_id] ].compact.min if provider_start
        end
      end

      def stable_provider_holding_start_dates(account_ids)
        rows = Holding.where(account_id: account_ids)
          .where.not(account_provider_id: nil)
          .group(:account_id, :date)
          .order(account_id: :asc, date: :desc)
          .pluck(:account_id, :date, Arel.sql("array_agg(security_id ORDER BY security_id)"))

        rows.group_by(&:first).transform_values do |account_rows|
          _account_id, latest_snapshot_date, latest_security_ids = account_rows.first
          next unless latest_snapshot_date.present?
          next latest_snapshot_date if latest_security_ids.blank?

          stable_dates = account_rows
            .take_while { |_id, _date, security_ids| security_ids == latest_security_ids }
            .map { |_id, date, _security_ids| date }

          stable_dates.last || latest_snapshot_date
        end
      end
  end

  # Normalizes chart series for linked investment accounts by trimming unsupported
  # history and aligning the inception boundary.
  def initialize(account:, series:, view: :balance)
    @account = account
    @series = series
    @view = view
  end

  # Trims points before supported history and aligns the series inception
  # with the balance before the first activity, so a deposit on the opening
  # day reads as a change in value rather than as the starting value.
  def normalize
    return series unless account.linked? && account.balance_type == :investment

    first_supported_history_date = supported_history_start_date
    return series unless first_supported_history_date.present?

    active_points = series.values.select { |value| value.date >= first_supported_history_date }
    # Before the split starts, the balances of an account with reported NAV
    # hold all of it as holdings, so a view of either part shows nothing.
    return view.to_sym != :balance && reported_nav_start_date ? empty_series : series if active_points.blank?

    opening_money = Money.new(opening_amount(first_supported_history_date), active_points.first.value.currency)

    if first_supported_history_date >= series.start_date && active_points.first.date > first_supported_history_date &&
       !reported_history_start?(first_supported_history_date)
      # Periodic sampling missed the exact opening date (e.g. coarse 1-month or
      # 1-week intervals): prepend an anchor point on the exact opening date with
      # the initial balance (e.g. $0), only when the inception date falls within
      # the requested series date range. A start taken from the broker's
      # reported NAV, or from the account's opening anchor for an account
      # with NAV only, is not an opening from zero, so nothing is prepended.
      active_points = [ opening_point(date: first_supported_history_date, date_formatted: nil, value: opening_money), *active_points ]
    elsif active_points.first.date == first_supported_history_date &&
          resets_point_on?(first_supported_history_date)
      # Sampling landed exactly on the opening date (e.g. a daily "All" chart)
      # and that date is the first provider activity date: the first point
      # carries the day's closing balance, which already includes the first
      # activity. Reset it to the balance before that activity (#3959).
      # When the inception date comes from provider holdings rather than
      # activity, the first point is genuine supported history and is kept.
      first_point = active_points.first
      active_points = [
        opening_point(date: first_point.date, date_formatted: first_point.date_formatted, value: opening_money),
        *active_points.drop(1)
      ]
    end

    return series if unchanged?(active_points)

    Series.new(
      start_date: active_points.first.date,
      end_date: series.end_date,
      interval: series.interval,
      values: active_points,
      favorable_direction: series.favorable_direction
    )
  end

  # Where provider history begins, or the first transaction or trade the user
  # imported or entered before it. Such entries only extend provider history:
  # without any, the series is not trimmed and they must not start trimming it.
  def supported_history_start_date
    return @supported_history_start_date if defined?(@supported_history_start_date)

    @supported_history_start_date = provider_history_start_date &&
      [ provider_history_start_date, first_activity_date ].compact.min
  end

  # True when a point the balance query sampled on `date` is replaced by the
  # balance before that day's activity: the date is where supported history
  # starts and is the first activity date, the provider's or the user's. The
  # replacement can equal the day's close, so its value cannot tell it apart.
  def resets_point_on?(date)
    date.present? && date == supported_history_start_date &&
      (date == first_provider_activity_date || starts_before_provider_history?)
  end

  private

    # A broker's reported NAV supports the total balance only: before its
    # other data starts, the cash and holdings split is unknown.
    def provider_nav_start_date
      reported_nav_start_date if view.to_sym == :balance
    end

    def reported_nav_start_date
      return @reported_nav_start_date if defined?(@reported_nav_start_date)

      @reported_nav_start_date = self.class.provider_nav_start_dates([ account.id ])[account.id]
    end

    # For a series other than the total, an account with reported NAV and
    # no other provider history starts where the materializer does. The NAV is
    # looked up last: most linked accounts have other history.
    def balance_split_start_date
      return @balance_split_start_date if defined?(@balance_split_start_date)

      @balance_split_start_date =
        if view.to_sym != :balance && first_provider_activity_date.nil? && stable_provider_holding_start_date.nil? && reported_nav_start_date
          self.class.balance_split_start_dates([ account.id ])[account.id]
        end
    end

    # True when supported history starts at the broker's first reported NAV
    # rather than at the first provider activity.
    def reported_history_start?(date)
      (date == provider_nav_start_date && date != first_provider_activity_date) ||
        date == balance_split_start_date
    end

    # The balance just before the first activity. When the user's own entries
    # start the history, the account may already have held money, so it is the
    # stored start of that day. Otherwise: 0 for views that measure change
    # (gains, holdings), the opening anchor balance for balance views when the
    # anchor marks the inception date, 0 otherwise.
    def opening_amount(first_supported_history_date)
      return user_history_opening_amount if starts_before_provider_history?

      case view.to_sym
      when :gains, :holdings_balance
        0
      when :cash_balance, :balance
        if account.has_opening_anchor? && first_supported_history_date == account.opening_anchor_date
          account.opening_anchor_balance || 0
        else
          0
        end
      else
        0
      end
    end

    def user_history_opening_amount
      balance = account.balances.find_by(date: supported_history_start_date, currency: account.currency)

      case view.to_sym
      when :balance then balance&.start_balance
      when :cash_balance then balance&.start_cash_balance
      when :holdings_balance then balance&.start_non_cash_balance
      end || 0
    end

    def empty_series
      Series.new(
        start_date: series.start_date,
        end_date: series.end_date,
        interval: series.interval,
        values: [],
        favorable_direction: series.favorable_direction
      )
    end

    def opening_point(date:, date_formatted:, value:)
      Series::Value.new(
        date: date,
        date_formatted: date_formatted || Series.format_date(date),
        value: value,
        trend: Trend.new(
          current: value,
          previous: nil,
          favorable_direction: series.favorable_direction
        )
      )
    end

    # The series is untouched when trimming and inception alignment changed
    # neither the dates nor the values of the points.
    def unchanged?(active_points)
      active_points.first&.date == series.values.first&.date &&
        active_points.length == series.values.length &&
        active_points.first&.value == series.values.first&.value
    end

    def starts_before_provider_history?
      supported_history_start_date.present? && supported_history_start_date < provider_history_start_date
    end

    def provider_history_start_date
      return @provider_history_start_date if defined?(@provider_history_start_date)

      @provider_history_start_date = [
        first_provider_activity_date,
        stable_provider_holding_start_date,
        provider_nav_start_date
      ].compact.min || balance_split_start_date
    end

    def first_provider_activity_date
      return @first_provider_activity_date if defined?(@first_provider_activity_date)

      @first_provider_activity_date = self.class.activity_entries(account.entries).where.not(source: nil).minimum(:date)
    end

    def first_activity_date
      @first_activity_date ||= self.class.activity_entries(account.entries).minimum(:date)
    end

    def provider_holdings_scope
      @provider_holdings_scope ||= account.holdings.where.not(account_provider_id: nil)
    end

    def stable_provider_holding_start_date
      return @stable_provider_holding_start_date if defined?(@stable_provider_holding_start_date)

      @stable_provider_holding_start_date = find_stable_provider_holding_start_date
    end

    def find_stable_provider_holding_start_date
      date_security_pairs = provider_holdings_scope
        .group(:date)
        .order(date: :desc)
        .pluck(:date, Arel.sql("array_agg(security_id ORDER BY security_id)"))
      latest_snapshot_date, latest_security_ids = date_security_pairs.first
      return unless latest_snapshot_date.present?
      return latest_snapshot_date if latest_security_ids.blank?

      stable_dates = date_security_pairs
        .take_while { |_date, security_ids| security_ids == latest_security_ids }
        .map(&:first)

      stable_dates.last || latest_snapshot_date
    end
end
