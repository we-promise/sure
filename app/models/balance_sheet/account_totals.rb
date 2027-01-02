class BalanceSheet::AccountTotals
  def initialize(family, user: nil, sync_status_monitor:)
    @family = family
    @user = user
    @sync_status_monitor = sync_status_monitor
  end

  def asset_accounts
    @asset_accounts ||= account_rows.filter { |t| t.classification == "asset" }
  end

  def liability_accounts
    @liability_accounts ||= account_rows.filter { |t| t.classification == "liability" }
  end

  private
    attr_reader :family, :user, :sync_status_monitor

    AccountRow = Data.define(:account, :converted_balance, :is_syncing, :included_in_finances, :exclude_from_reports) do
      def syncing? = is_syncing
      def included_in_finances? = included_in_finances
      # Whether this account is excluded from financial reports, dashboards,
      # and exports.
      def exclude_from_reports? = exclude_from_reports

      # Allows Rails path helpers to generate URLs from the wrapper
      def to_param = account.to_param
      delegate_missing_to :account
    end

    def visible_accounts
      @visible_accounts ||= begin
        scope = family.accounts.visible.with_attached_logo
                  .includes(
                    :account_shares,
                    :accountable,
                    :plaid_account,
                    :simplefin_account,
                    account_providers: :provider
                  )
        scope = scope.accessible_by(user) if user
        scope
      end
    end

    def finance_account_ids
      @finance_account_ids ||= if user
        family.accounts.included_in_finances_for(user).pluck(:id).to_set
      else
        nil
      end
    end

    # Wraps each account in an AccountRow with its converted balance and sync status.
    def account_rows
      @account_rows ||= accounts.map do |account|
        AccountRow.new(
          account: account,
          converted_balance: converted_balance_for(account),
          is_syncing: sync_status_monitor.account_syncing?(account),
          included_in_finances: finance_account_ids.nil? || finance_account_ids.include?(account.id),
          exclude_from_reports: account.exclude_from_reports?
        )
      end
    end

    # The cached value is the set of accounts the user may see, so access is
    # named by the version of their shares rather than by the ids.
    def cache_key
      [ "balance_sheet", "versioned", "account_ids", family.id, family.currency, user&.id, AccountShare.access_version(user) ]
    end

    # Loads visible accounts, caching their IDs to speed up subsequent requests.
    # On cache miss, loads records once and writes IDs; on hit, filters by cached IDs.
    def accounts
      @accounts ||= begin
        # Taken once, before loading, so an account changed meanwhile isn't
        # stored as current.
        key = cache_key
        version = family.data_cache_version
        ids = Rails.cache.read(key, version: version)

        if ids
          visible_accounts.where(id: ids).to_a
        else
          records = visible_accounts.to_a
          Rails.cache.write(key, records.map(&:id), version: version)
          records
        end
      end
    end

    # Batch-fetches today's exchange rates for all foreign currencies present in accounts.
    # @return [Hash{String => Numeric}] currency code to rate mapping
    def exchange_rates
      @exchange_rates ||= begin
        foreign_currencies = accounts.filter_map { |a| a.currency if a.currency != family.currency }
        ExchangeRate.rates_for(foreign_currencies, to: family.currency, date: Date.current)
      end
    end

    # Converts an account's balance to the family's currency using pre-fetched exchange rates.
    # An account in a currency with no rate at all converts to 0, so it is
    # left out of every total rather than counted at 1; its row still
    # shows its own balance, and the page says the currency is missing.
    # @return [BigDecimal] balance in the family's currency
    def converted_balance_for(account)
      return account.balance if account.currency == family.currency

      rate = exchange_rates[account.currency]
      rate ? account.balance * rate : BigDecimal(0)
    end
end
