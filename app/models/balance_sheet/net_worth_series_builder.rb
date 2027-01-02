class BalanceSheet::NetWorthSeriesBuilder
  # `accounts:` (an Account relation) narrows the series to a subset of what
  # the user (or, without one, the family) would otherwise get, e.g. the
  # insights feed's accounts every member may see.
  def initialize(family, user: nil, accounts: nil)
    @family = family
    @user = user
    @accounts = accounts
  end

  def net_worth_series(period: Period.last_30_days)
    # Before the key, which loads the accounts: one changed after that must not
    # be stored as current.
    version = cache_version

    Rails.cache.fetch(cache_key(period), version: version) do
      builder = Balance::ChartSeriesBuilder.new(
        account_ids: historical_account_ids,
        account_active_until_dates: disabled_account_active_until_dates,
        currency: family.currency,
        period: period,
        favorable_direction: "up"
      )

      builder.balance_series
    end
  end

  private
    attr_reader :family, :user, :accounts

    def historical_accounts
      @historical_accounts ||= begin
        scope = historical_account_scope.relation
        scope = scope.where(id: accounts.select(:id)) if accounts
        scope.to_a
      end
    end

    def historical_account_ids
      @historical_account_ids ||= historical_accounts.map(&:id)
    end

    def disabled_account_active_until_dates
      @disabled_account_active_until_dates ||= BalanceSheet::HistoricalAccountScope.active_until_dates(historical_accounts)
    end

    def historical_account_scope
      @historical_account_scope ||= BalanceSheet::HistoricalAccountScope.new(family, user: user)
    end

    # Once per builder, like the accounts it loads: a later version must not be
    # stored with the accounts of an earlier one.
    def cache_version
      # A rate stored later can bring back an account the series left out.
      @cache_version ||= family.data_cache_version(rates: ExchangeRate.updated_at_version, today: Date.current)
    end

    # The account ids keep apart users, and `accounts:` subsets, that see
    # different accounts.
    def cache_key(period)
      [
        "balance_sheet", "versioned", "net_worth_series", ExchangeRate::CONVERSION_CACHE_VERSION,
        family.id, family.currency, user&.id, AccountShare.access_version(user), accounts_digest,
        period.start_date, period.end_date, period.interval
      ]
    end

    def accounts_digest
      Digest::MD5.hexdigest(historical_account_ids.sort.join(","))
    end
end
