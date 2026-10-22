class SaxoItem::Importer
  SNAPSHOT_FIELDS = %w[CashBalance OpenPositionsCount].freeze

  def initialize(item)
    @item = item
    @provider = item.saxo_provider
  end

  def import(sync)
    accounts = @provider.accounts
    identifiers = accounts.map { |raw| raw["AccountId"] }
    raise Provider::Saxo::Error, "Saxo returned duplicate accounts" unless identifiers.uniq.length == identifiers.length
    @item.refresh_saxo_accounts!(accounts)
    linked = @item.saxo_accounts.joins(:account_provider).includes(:account_provider, :account).to_a
    staged = linked.map do |account|
      raise Provider::Saxo::Error, "A linked Saxo account is missing" unless identifiers.include?(account.account_id)
      unless account.currency == account.account.currency
        raise Provider::Saxo::Error.new("Saxo account currency differs from the linked account", diagnostic: {
          stage: "accounts", reason: "currency_mismatch", account_provider_id: account.account_provider.id
        })
      end
      raw = account.raw_payload
      balance = @provider.balances(raw)
      unless balance["Currency"] == account.currency && SaxoAccount::Processor::ACCEPTED_CALCULATION_RELIABILITY.include?(balance["CalculationReliability"])
        raise Provider::Saxo::Error, "Saxo balance currency or reliability is invalid"
      end
      total = Provider::Saxo::Normalizer.decimal(balance["TotalValue"])
      cash = Provider::Saxo::Normalizer.decimal(balance["CashBalance"])
      positions = @provider.positions(raw)
      # Saxo values are live. Prices may move between the reads, but a trade in
      # between would pair this balance with holdings from another broker state.
      unless balance.values_at(*SNAPSHOT_FIELDS) == @provider.balances(raw).values_at(*SNAPSHOT_FIELDS)
        raise Provider::Saxo::Error.new("Saxo account changed during the sync", diagnostic: {
          stage: "balances", reason: "snapshot_changed", account_provider_id: account.account_provider.id
        })
      end
      # An incomplete positions list would close live holdings.
      unless positions.length == open_positions_count(balance)
        raise Provider::Saxo::Error.new("Saxo positions do not match the open position count", diagnostic: {
          stage: "positions", reason: "count_mismatch", account_provider_id: account.account_provider.id
        })
      end
      since = if sync.window_start_date
        [ sync.window_start_date, @item.sync_start_date ].max
      elsif account.history_synced_on
        [ account.history_synced_on - 60, @item.sync_start_date ].max
      else
        @item.sync_start_date
      end
      rows = @provider.history(raw, since: since, until_date: [ sync.window_end_date || Date.current, Date.current ].min)
      normalized = normalize_history(account, rows)
      processor = SaxoAccount::Processor.new(account)
      holdings = processor.normalize_positions(positions)
      [ account, total, cash, positions, rows, normalized, holdings ]
    end
    # Every linked account is validated before any financial record is changed.
    imported = []
    ApplicationRecord.transaction do
      synced_through = [ sync.window_end_date || Date.current, Date.current ].min
      staged.each do |account, total, cash, positions, rows, normalized, holdings|
        # An account unlinked while its data was fetched is now manual: leave it.
        # The lock makes an unlink wait for this import instead.
        next unless AccountProvider.lock.exists?(id: account.account_provider.id, account_id: account.account.id)

        imported << account
        account.update!(
          current_balance: total,
          cash_balance: cash,
          raw_holdings_payload: positions,
          raw_transactions_payload: rows
        )
        SaxoAccount::Processor.new(account).process(normalized, holdings)
        # An overlapping import may have advanced the cursor since `linked` was loaded.
        stored_synced_on = SaxoAccount.lock.where(id: account.id).pick(:history_synced_on)
        account.update!(history_synced_on: [ stored_synced_on, synced_through ].compact.max)
      end
      @item.update!(pending_account_setup: @item.unlinked_accounts_count.positive?)
    end
    imported.each do |provider_account|
      provider_account.account.sync_later(
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )
    end
    @item.family.auto_match_transfers!
  end

  private
    def open_positions_count(balance)
      count = balance["OpenPositionsCount"]
      raise Provider::Saxo::Error, "Saxo balance has no open position count" unless count.is_a?(Integer) && count >= 0

      count
    end

    def normalize_history(account, rows)
      Provider::Saxo::Normalizer.new(account_id: account.account_id, currency: account.currency).call(rows)
    rescue Provider::Saxo::Error => error
      error.diagnostic[:account_provider_id] = account.account_provider.id
      raise
    end
end
