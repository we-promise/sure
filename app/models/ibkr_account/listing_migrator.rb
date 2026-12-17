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
# row whose IBKR holdings of the account are all of that contract, in that
# currency, with at least one there to say so. The account's trades in that
# currency (IBKR's, and ones imported or entered by hand, which landed on the
# row by ticker), its calculated holdings, lots and the contract's dividends
# move with them. A row that also holds another provider's holding, a trade
# in another currency or a holding the user remapped stays as it is, and so
# does one whose move would meet another provider's or contract's holding,
# or a cost basis or remap the user set, on the listing's row. Everything of
# a row moves in one transaction, or nothing does.
#
# A row that stays keeps its history while the report imports onto the
# listing's row, so the position is split between the two until what blocked
# the move is gone and a later report names the listing again; the evidence
# is not kept between syncs. Each refusal is logged.
class IbkrAccount::ListingMigrator
  include IbkrAccount::DataHelpers

  MIGRATED_CATEGORIES = %w[STK FUND].freeze

  def initialize(ibkr_account)
    @ibkr_account = ibkr_account
  end

  # Returns the "TICKER (CURRENCY)" pairs whose move failed, so a caller
  # that would not see the report again can retry it. A refused move is not a
  # failure: it is decided again on every sync.
  def migrate
    return [] unless account && provider_id

    reported_listings.filter_map do |(ticker, currency), (conid, mic)|
      migrate_contract(ticker, currency, conid, mic)
      nil
    rescue => e
      DebugLogEntry.capture(
        category: "provider_sync_error", level: "error",
        message: "IBKR listing migration failed for #{ticker} (#{currency}): #{e.message}",
        source: self.class.name, provider_key: "ibkr", account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ticker: ticker, currency: currency, conid: conid, mic: mic, error_class: e.class.name }
      )
      "#{ticker} (#{currency})"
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
      # The row resolve_security picks for the listing, so the history lands
      # where the import puts the report.
      target = Security.find_by_ticker_and_exchange(ticker: ticker, exchange_operating_mic: mic)
      sources = Security.where("UPPER(ticker) = ?", ticker).where.not(id: target&.id).to_a
      sources.select! { |source| account_history?(source, currency) }
      return if sources.empty?

      # Another sync can create the listing's row after the lookup above, so
      # it may now be among the sources; it must never move onto itself.
      target ||= listing_security(ticker, mic)
      return unless target

      sources.reject { |source| source.id == target.id }.each do |source|
        Security.transaction(requires_new: true) do
          # The account first, as other writers of its holdings take it.
          Account.where(id: account.id).lock.pick(:id)
          # Another provider's import does not take the account lock, so the
          # row's holdings are locked before they are checked, and only those
          # move.
          holding_ids = account.holdings.where(security_id: source.id).order(:id).lock.pluck(:id)
          # The same for its trades, so a replay that changes a trade's
          # currency either lands before the currency check or waits.
          trade_ids = account_trades(source).order(:id).lock.pluck(:id)
          stale_ids = movable_collisions(source, target, currency, conid, holding_ids)
          if stale_ids
            move_history(source, target, conid, holding_ids, trade_ids, stale_ids)
          elsif ibkr_holdings(source, currency).exists?
            # A row with only trades (a closed position, or another listing's
            # trades) is expected to stay, so only a held position is logged.
            capture_refusal(source, target, currency, conid)
          end
        end
      end
    end

    def capture_refusal(source, target, currency, conid)
      DebugLogEntry.capture(
        category: "provider_sync_error", level: "warn",
        message: "IBKR history of #{source.ticker} (#{currency}) stays on its current security: it cannot move to the reported listing whole",
        source: self.class.name, provider_key: "ibkr", account_provider: @ibkr_account.account_provider,
        family: @ibkr_account.ibkr_item&.family,
        metadata: { ticker: source.ticker, currency: currency, conid: conid, source_security_id: source.id, target_security_id: target.id }
      )
    end

    def listing_security(ticker, mic)
      create_security_from_row(ticker, mic)
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      Security.find_by_ticker_and_exchange(ticker: ticker, exchange_operating_mic: mic)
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

    # The ids of the holdings the move replaces, or nil when the row's
    # history cannot move whole.
    def movable_collisions(source, target, currency, conid, holding_ids)
      prefix = "ibkr_#{@ibkr_account.ibkr_account_id}_#{conid}_"
      holdings = account.holdings.where(security_id: source.id)

      # Nothing on the row but this contract's IBKR history in this currency,
      # and at least one of its holdings to say the history is this contract's.
      return nil unless holdings.where.not(account_provider_id: [ provider_id, nil ]).none?
      return nil unless holdings.where(account_provider_id: provider_id).where.not(currency: currency).none?
      return nil unless ibkr_holdings(source, currency).exists?
      # Every snapshot on the row, also one kept through an unlink, is this
      # contract's in this currency.
      external_ids = holdings.where.not(external_id: [ nil, "" ]).pluck(:external_id)
      return nil unless external_ids.all? { |id| id.start_with?(prefix) && id.end_with?("_#{currency}") }
      # A remap onto the row, or away from it, is the user's: moving the
      # history under it would cut it from the rows it carries over from.
      return nil if holdings.where(security_locked: true).exists?
      return nil if account.holdings.where(provider_security_id: source.id, security_locked: true).exists?
      return nil unless account_trades(source).where.not(currency: currency).none?

      # Only the locked holdings move, so only they can replace one on the
      # listing's row.
      collision_survivors(holdings.where(id: holding_ids), target, prefix)
    end

    # Where the listing's row already has the account's holding of a day and
    # currency, a provider's snapshot is kept over a calculated holding (which
    # every sync rewrites), and otherwise the one written last, as
    # Security::Merger keeps it. That holds only for this contract's IBKR holding or a calculated one:
    # another provider's or contract's holding, or a cost basis or remap the
    # user set on either row, keeps the whole history where it is. Both rows
    # stay locked until the move commits.
    def collision_survivors(holdings, target, prefix)
      collisions = holdings
        .joins(Holding.sanitize_sql_array([ <<~SQL, target.id ]))
          INNER JOIN holdings kept ON kept.security_id = ?
            AND kept.account_id = holdings.account_id
            AND kept.date = holdings.date
            AND kept.currency = holdings.currency
        SQL
        .lock
        .pluck(
          "holdings.id", "holdings.updated_at", "holdings.cost_basis_locked", "holdings.account_provider_id", "holdings.external_id",
          "kept.id", "kept.updated_at", "kept.account_provider_id", "kept.external_id", "kept.cost_basis_locked", "kept.security_locked"
        )

      collisions.each_with_object([]) do |(id, updated_at, cost_locked, own_provider_id, own_external_id, kept_id, kept_updated_at, kept_provider_id, kept_external_id, kept_cost_locked, kept_remapped), stale|
        return nil if cost_locked || kept_cost_locked || kept_remapped
        # Kept only if calculated, or this contract's snapshot, linked or
        # kept through an unlink.
        if kept_external_id.blank?
          return nil unless kept_provider_id.nil?
        else
          return nil unless kept_external_id.start_with?(prefix) && [ nil, provider_id ].include?(kept_provider_id)
        end

        # A snapshot, also one kept through an unlink, outranks a calculated
        # holding.
        rank = [ snapshot?(own_provider_id, own_external_id), updated_at ]
        kept_rank = [ snapshot?(kept_provider_id, kept_external_id), kept_updated_at ]
        stale << ((rank <=> kept_rank) > 0 ? kept_id : id)
      end
    end

    def snapshot?(provider_id, external_id)
      (provider_id || external_id.present?) ? 1 : 0
    end

    def move_history(source, target, conid, holding_ids, trade_ids, stale_ids)
      now = Time.current
      holdings = Holding.where(id: holding_ids - stale_ids)
      Holding.where(id: stale_ids).delete_all if stale_ids.any?
      holdings.where(provider_security_id: source.id).update_all(provider_security_id: target.id)
      # Holdings keep the time they were written: the latest provider write
      # is read by it.
      holdings.update_all(security_id: target.id)

      Trade.where(id: trade_ids).update_all(security_id: target.id, updated_at: now)
      # Cached investment flows are keyed by their entries' updated_at.
      account.entries.where(entryable_type: "Trade", entryable_id: trade_ids).update_all(updated_at: now)
      lots = account.holding_lots.where(security_id: source.id)
      HoldingLot.move!(derived: lots.derived, opening: lots.opening, to: target)

      account.entries.where(source: "ibkr", entryable_type: "Transaction")
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
        .where("transactions.extra ->> 'security_id' = ?", source.id.to_s)
        .where("transactions.extra -> 'ibkr' ->> 'conid' = ?", conid)
        .pluck("transactions.id")
        .each_slice(500) do |ids|
          Transaction.where(id: ids).update_all([ "extra = jsonb_set(extra, '{security_id}', to_jsonb(?::text)), updated_at = ?", target.id.to_s, now ])
          account.entries.where(entryable_type: "Transaction", entryable_id: ids).update_all(updated_at: now)
        end
    end
end
