# Before a report is imported, moves this account's IBKR history of a contract
# onto the security of the listing the report names for it.
#
# The import used to resolve securities by ticker alone, so an account's
# history sits on a row without an exchange (or on another listing of the
# ticker). Once the Flex query reports Listing Exchange, the import resolves
# the contract to its listing's row, and without this move the position would
# restart there with none of its trades, lots or income.
#
# A (ticker, currency) moves only when every STK or FUND row of it in the
# report names the same known listing and the same contract, and only from a
# row that holds nothing of the account but that contract's IBKR history:
# its IBKR holdings and trades in that currency, and the account's
# calculated holdings, lots and dividends of it.
# A row that also holds another contract, another provider's holdings, a
# trade the user entered or a holding the user remapped stays as it is.
# Everything of a row moves in one transaction, or nothing does.
class IbkrAccount::ListingMigrator
  include IbkrAccount::DataHelpers

  MIGRATED_CATEGORIES = %w[STK FUND].freeze

  def initialize(ibkr_account)
    @ibkr_account = ibkr_account
  end

  def migrate
    return unless account && provider_id

    reported_listings.each do |(ticker, currency), (conid, mic)|
      migrate_contract(ticker, currency, conid, mic)
    rescue => e
      DebugLogEntry.capture(
        category: "provider_sync_error", level: "error",
        message: "IBKR listing migration failed for #{ticker} (#{currency}): #{e.message}",
        source: self.class.name, provider_key: "ibkr", account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ticker: ticker, currency: currency, conid: conid, mic: mic, error_class: e.class.name }
      )
    end
  end

  private

    def account
      @account ||= @ibkr_account.current_account
    end

    def provider_id
      @ibkr_account.account_provider&.id
    end

    # { [ticker, currency] => [conid, mic] } for each pair the report names
    # one listing and one contract for. A section whose query leaves the
    # field out says nothing; a blank or unknown listing in one that has it
    # leaves the pair ambiguous.
    def reported_listings
      rows = [ raw_position_rows, raw_trade_rows ].flat_map do |section|
        section.any? { |row| row.key?(:listing_exchange) } ? section : []
      end

      rows
        .select { |row| MIGRATED_CATEGORIES.include?(asset_category(row)) }
        .group_by { |row| [ row[:symbol].to_s.strip.upcase, extract_currency(row) ] }
        .filter_map do |(ticker, currency), group|
          next if ticker.blank? || currency.blank?

          mics = group.map { |row| listing_exchange_mic(row) }.uniq
          conids = group.map { |row| row[:conid].to_s.strip }.uniq
          next unless mics.size == 1 && mics.first && conids.size == 1 && conids.first.present?

          [ [ ticker, currency ], [ conids.first, mics.first ] ]
        end
        .to_h
    end

    def migrate_contract(ticker, currency, conid, mic)
      sources = Security.where("UPPER(ticker) = ?", ticker).to_a
      target = sources.find { |security| Security.canonical_exchange_operating_mic(security.exchange_operating_mic) == mic }
      sources -= [ target ]
      sources.select! { |source| account_history?(source, currency) }
      return if sources.empty?

      target ||= create_security_from_row(ticker, mic)
      sources.each do |source|
        Security.transaction(requires_new: true) do
          # The account first, as other writers of its holdings take it.
          Account.where(id: account.id).lock.pick(:id)
          move_history(source, target, currency, conid) if movable?(source, target, currency, conid)
        end
      end
    end

    def account_history?(source, currency)
      ibkr_holdings(source, currency).exists? || ibkr_trades(source, currency).exists?
    end

    def ibkr_holdings(security, currency)
      account.holdings.where(security_id: security.id, account_provider_id: provider_id, currency: currency)
    end

    def ibkr_trades(security, currency)
      Trade.where(security_id: security.id, currency: currency)
        .where(id: account.entries.where(source: "ibkr", entryable_type: "Trade").select(:entryable_id))
    end

    def account_trades(security)
      Trade.where(security_id: security.id).where(id: account.entries.where(entryable_type: "Trade").select(:entryable_id))
    end

    def movable?(source, target, currency, conid)
      prefix = "ibkr_#{@ibkr_account.ibkr_account_id}_#{conid}_"
      holdings = account.holdings.where(security_id: source.id)

      # Nothing on the row but this contract's IBKR history in this currency.
      return false unless holdings.where.not(account_provider_id: [ provider_id, nil ]).none?
      return false unless holdings.where(account_provider_id: provider_id).where.not(currency: currency).none?
      return false unless ibkr_holdings(source, currency).pluck(:external_id).all? { |id| id.to_s.start_with?(prefix) }
      return false if holdings.where(security_locked: true).exists?
      return false unless account_trades(source).where.not(id: ibkr_trades(source, currency).select(:id)).none?

      # The listing's row has no other provider's holding on a day the move
      # brings one to.
      account.holdings.where(security_id: target.id, date: holdings.select(:date))
        .where.not(account_provider_id: [ provider_id, nil ]).none?
    end

    def move_history(source, target, currency, conid)
      now = Time.current
      holdings = account.holdings.where(security_id: source.id)
      drop_colliding_holdings(holdings, target)
      holdings.where(provider_security_id: source.id).update_all(provider_security_id: target.id)
      # Holdings keep the time they were written: the latest provider write
      # is read by it.
      holdings.update_all(security_id: target.id)

      ibkr_trades(source, currency).update_all(security_id: target.id, updated_at: now)
      lots = account.holding_lots.where(security_id: source.id)
      HoldingLot.move!(derived: lots.derived, opening: lots.opening, to: target)

      account.entries.where(source: "ibkr", entryable_type: "Transaction")
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
        .where("transactions.extra ->> 'security_id' = ?", source.id.to_s)
        .where("transactions.extra -> 'ibkr' ->> 'conid' = ?", conid)
        .pluck("transactions.id")
        .each_slice(500) do |ids|
          Transaction.where(id: ids).update_all([ "extra = jsonb_set(extra, '{security_id}', to_jsonb(?::text)), updated_at = ?", target.id.to_s, now ])
        end
    end

    # Where the listing's row already has the account's holding of a day, the
    # one written last is kept, as Security::Merger keeps it.
    def drop_colliding_holdings(holdings, target)
      collisions = holdings
        .joins(Holding.sanitize_sql_array([ <<~SQL, target.id ]))
          INNER JOIN holdings kept ON kept.security_id = ?
            AND kept.account_id = holdings.account_id
            AND kept.date = holdings.date
            AND kept.currency = holdings.currency
        SQL
        .pluck("holdings.id", "holdings.updated_at", "kept.id", "kept.updated_at")

      stale_ids = collisions.map { |id, updated_at, kept_id, kept_updated_at| updated_at > kept_updated_at ? kept_id : id }
      Holding.where(id: stale_ids).delete_all if stale_ids.any?
    end
end
