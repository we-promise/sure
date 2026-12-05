class BalanceSheet::AccountTotals
  # Accountables whose value is their latest valuation rather than a ledger sum:
  # a house is worth what it was last valued at, not what the cache says.
  VALUATION_VALUED_ACCOUNTABLES = %w[Property Vehicle].freeze

  # Accountables whose balance is the sum of their own entries (see
  # `authoritative_balance`).
  LEDGER_VALUED_ACCOUNTABLES = %w[Loan CreditCard OtherLiability].freeze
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

    # Returns the cache key for storing visible account IDs, invalidated on data updates.
    def cache_key
      shares_version = user ? AccountShare.where(user: user).maximum(:updated_at)&.to_i : nil
      family.build_cache_key(
        [ "balance_sheet_account_ids", user&.id, shares_version ].compact.join("_"),
        invalidate_on_data_updates: true
      )
    end

    # Loads visible accounts, caching their IDs to speed up subsequent requests.
    # On cache miss, loads records once and writes IDs; on hit, filters by cached IDs.
    def accounts
      @accounts ||= begin
        ids = Rails.cache.read(cache_key)

        if ids
          visible_accounts.where(id: ids).to_a
        else
          records = visible_accounts.to_a
          Rails.cache.write(cache_key, records.map(&:id))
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
      balance = authoritative_balance(account)
      return balance if account.currency == family.currency

      rate = exchange_rates[account.currency]
      rate ? balance * rate : BigDecimal(0)
    end

    # `accounts.balance` is a cache that a sync, an edit or an import updates.
    # The account's own current anchor is the figure its history ends at, and
    # the two can disagree: a stale cache is what made the balance sheet report
    # 3 197.46 against its own series of 473 197.46, dropping a 350 000 property
    # from `assets.current` and a 120 000 loan from the liabilities.
    def authoritative_balance(account)
      anchor = current_anchors[account.id]
      return anchor unless anchor.nil?

      # A property or a vehicle is worth its latest valuation, not the cache: an
      # import that writes a valuation entry never refreshes `accounts.balance`,
      # which is how a 350 000 house ended up missing from `assets.current` while
      # its own series counted it. A cash or liability account falls through to
      # the cache, because its latest valuation is only an opening anchor.
      if VALUATION_VALUED_ACCOUNTABLES.include?(account.accountable_type)
        latest = latest_valuations[account.id]
        return latest unless latest.nil?
      end

      # A liability is its latest valuation when it has one (an anchor says what
      # is owed now), and only otherwise the sum of its entries — the shape an
      # import leaves behind: a loan with no balance history, whose entries are
      # the disbursements (120 000 of debt reading as 0 in the cache). Summing a
      # liability that *does* have an anchor adds the bookings on top of a figure
      # that already contains them: a credit card at 19.66 read as -27.02.
      if LEDGER_VALUED_ACCOUNTABLES.include?(account.accountable_type)
        # A synced liability keeps the figure its bank reports. Rebuilding it from
        # an older reconciliation ignores that the bank's balance already contains
        # everything up to now: a card at 19.66 read as 22.98 from a reconciliation
        # of 50 minus a later 27.02.
        return account.balance if account.linked?

        # An amortizing loan: the replay knows how much of each installment was
        # interest, so the debt is the origination amount plus the principal that
        # actually moved — summing the installments treats interest as repaid.
        if (principal = loan_principal_net(account))
          return account.opening_anchor_balance.to_d + principal
        end

        # An anchor states what was owed *on its date*, not what is owed now. An
        # opening anchor is where the history starts, so the entries after it are
        # exactly what it does not contain: a loan imported with 120 000 of
        # opening debt and 5 000 of repayments owes 115 000, not 120 000. A
        # reconciliation is a point in time as well — returning it alone would
        # hide every repayment booked since the day it was taken.
        anchor = ledger_anchors[account.id]
        if anchor
          amount, date = anchor
          return amount + ledger_movements_after_anchors.fetch(account.id, 0).to_d if date.present?
        end

        return anchor.first.to_d unless anchor.nil?

        # Only an account the import created has nothing else to go by, and there
        # the entries are the disbursements a loan's debt consists of.
        return ledger_sums[account.id].to_d if ledger_sums.key?(account.id)
      end

      account.balance
    end

    # Every valuation of the sheet's accounts, newest first, in one query. Asking
    # per account — which `Account::CurrentBalanceManager` does, twice when there is
    # no anchor — cost the portfolio page ten queries, which its budget caught.
    def valuations_by_account
      @valuations_by_account ||= begin
        account_ids = accounts.map(&:id)
        if account_ids.empty?
          []
        else
          Valuation
            .joins(:entry)
            .where(entries: { account_id: account_ids })
            .order("entries.date DESC, entries.id DESC")
            .pluck("entries.account_id", "valuations.kind", "entries.amount", "entries.date", "entries.currency")
        end
      end
    end

    # { account_id => amount }, the anchor that states what is owed now.
    def current_anchors
      @current_anchors ||= newest_valuations { |kind| kind == "current_anchor" }
        .transform_values(&:first)
    end

    # { account_id => [amount, date] } of the newest anchor that is not an
    # opening balance; an opening balance is where the history starts.
    def ledger_anchors
      @ledger_anchors ||= newest_valuations { |kind| kind != "opening_anchor" }
    end

    # { account_id => amount }, the newest valuation of any kind.
    def latest_valuations
      @latest_valuations ||= newest_valuations { |_kind| true }
        .transform_values(&:first)
    end

    # The newest valuation of each account the block accepts, in the account's own
    # currency, as { account_id => [amount, date] }.
    def newest_valuations
      accounts_by_id = accounts.index_by(&:id)

      valuations_by_account.each_with_object({}) do |(account_id, kind, amount, date, currency), newest|
        next if newest.key?(account_id)
        next unless yield(kind)

        converted = convert_amount(amount, currency, accounts_by_id[account_id], date)
        next if converted.nil?

        newest[account_id] = [ converted.to_d, date ]
      end
    end

    # The entries of every liability the import created and that has no anchor at
    # all, summed per account in one query.
    def ledger_sums
      @ledger_sums ||= begin
        account_ids = accounts
          .select { |account| LEDGER_VALUED_ACCOUNTABLES.include?(account.accountable_type) && !account.linked? }
          .map(&:id)

        sum_entries(account_ids)
      end
    end

    # The bookings that came after each liability's newest anchor: what the anchor
    # does not contain, so the anchor plus these is the balance now. Only the
    # liabilities that use this reconstruction are asked for, and only the entries
    # after their own anchor are loaded: one anchored loan must not pull the whole
    # history of every account that has a reconciliation.
    def ledger_movements_after_anchors
      @ledger_movements_after_anchors ||= begin
        anchors = ledger_anchors.select do |account_id, (_amount, date)|
          account = accounts_by_id[account_id]
          date.present? && account.present? && LEDGER_VALUED_ACCOUNTABLES.include?(account.accountable_type)
        end
        sums = Hash.new { |hash, key| hash[key] = BigDecimal(0) }

        entries_after_anchors(anchors).each do |account_id, date, amount, currency, stored_rate|
          anchor_date = anchors.dig(account_id, 1)
          next unless date > anchor_date

          converted = convert_amount(amount, currency, accounts_by_id[account_id], date, stored_rate)
          sums[account_id] += converted.to_d unless converted.nil?
        end

        sums
      end
    end

    # Each account after its own anchor, as one predicate: built with Arel rather
    # than a repeated SQL fragment, so nothing but bind values ever reaches the query.
    def entries_after_anchors(anchors)
      return [] if anchors.empty?

      table = Entry.arel_table
      predicate = anchors.reduce(nil) do |node, (account_id, (_amount, date))|
        clause = table[:account_id].eq(account_id).and(table[:date].gt(date))
        node ? node.or(clause) : clause
      end

      entry_rows(Entry.where(predicate))
    end

    # Entries summed in the account's currency, so a booking in another currency
    # is not added to the ledger at its own face value.
    def sum_entries(account_ids)
      return {} if account_ids.empty?

      sums = Hash.new { |hash, key| hash[key] = BigDecimal(0) }

      entry_rows(Entry.where(account_id: account_ids)).each do |account_id, date, amount, currency, stored_rate|
        converted = convert_amount(amount, currency, accounts_by_id[account_id], date, stored_rate)
        sums[account_id] += converted.to_d unless converted.nil?
      end

      sums
    end

    # Entry amounts with the rate a transaction stored for itself, in date order
    # of nothing in particular: callers filter by account and date.
    def entry_rows(scope)
      scope
        .joins("LEFT JOIN transactions ON transactions.id = entries.entryable_id " \
               "AND entries.entryable_type = 'Transaction'")
        # A scheduled or pending booking is not part of the balance yet, the same
        # rule `Balance::SyncCache` follows.
        .excluding_pending
        .excluding_scheduled
        .excluding_split_parents
        .pluck("entries.account_id", "entries.date", "entries.amount", "entries.currency",
               Arel.sql("transactions.extra->>'exchange_rate'"))
    end

    def accounts_by_id
      @accounts_by_id ||= accounts.map { |account| [ account.id, account ] }.to_h
    end

    # How much principal an amortizing loan has repaid, from the same replay its
    # balance history uses; nil when that replay does not apply (not amortizable,
    # or an opening anchor that is not the origination).
    def loan_principal_net(account)
      @loan_principal_net ||= {}
      return @loan_principal_net[account.id] if @loan_principal_net.key?(account.id)

      @loan_principal_net[account.id] = begin
        if account.accountable_type == "Loan" && account.loan
          sync_cache = Balance::SyncCache.new(account, report_missing_rates: false)
          payments = Loan::PrincipalPayments.for(account.loan, entries: sync_cache.entries)
          if payments
            payments.changes.values.sum(BigDecimal(0)) { |change| change.net.to_d }
          end
        end
      end
    end

    # An amount in the account's own currency, at the rate the transaction stored
    # for itself when it has one (`Balance::SyncCache` does the same) and the
    # dated market rate otherwise. A missing rate leaves the amount out rather
    # than counting it 1:1.
    def convert_amount(amount, currency, account, date, stored_rate = nil)
      return if account.nil?
      return amount.to_d if currency.blank? || currency == account.currency

      Money.new(amount, currency)
        .exchange_to(account.currency, date: date, custom_rate: custom_rate(stored_rate))
        .amount
    rescue Money::ConversionError, ArgumentError, TypeError
      nil
    end

    def custom_rate(stored_rate)
      return if stored_rate.blank?

      rate = BigDecimal(stored_rate.to_s)
      rate if rate.finite? && rate.positive?
    end
end
