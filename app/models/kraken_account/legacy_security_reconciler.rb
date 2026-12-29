# frozen_string_literal: true

# Moves one Kraken account's records from a legacy security to the canonical
# one, when both exist.
#
# Kraken's NANO resolved to CRYPTO:NANO until it was canonicalised to XNO. If no
# CRYPTO:XNO existed yet, the resolver renames the old record and nothing else
# is needed. If CRYPTO:XNO already existed (another integration created it), the
# old record stays, and without this the account's earlier trades and snapshots
# would stay on CRYPTO:NANO while new ones land on CRYPTO:XNO: one position split
# in two, and counted twice on a day with a snapshot under each.
#
# Only this account's Kraken records move; trades and holdings of other
# integrations, and manual ones, are left as they are. A holding the user locked
# moves its provider identity (so the next sync updates it rather than importing
# a second copy) but keeps its locked cost basis and its remapped security.
#
# #reconcile returns the [security_id, date] positions it had to leave on the
# legacy security because the canonical row belongs to another source. The
# holdings import skips those, so it does not claim that row and overwrite it.
class KrakenAccount::LegacySecurityReconciler
  def initialize(kraken_account)
    @kraken_account = kraken_account
  end

  def reconcile
    @kept_positions = []
    return @kept_positions if account.nil?

    KrakenAccount::SecurityResolver.coexisting_legacy_securities.each do |canonical, legacy|
      Account.transaction { move(legacy, canonical) }
    end
    @kept_positions
  rescue StandardError => e
    Rails.logger.error "KrakenAccount::LegacySecurityReconciler - error: #{e.message}"
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "error",
      message: "Moving Kraken records to the canonical security failed and was rolled back: #{e.message}",
      source: self.class.name,
      provider_key: "kraken",
      family: kraken_account.kraken_item&.family,
      account: account,
      account_provider: kraken_account.account_provider,
      metadata: { error_class: e.class.name }
    )
    @kept_positions
  end

  private

    attr_reader :kraken_account

    def account
      kraken_account.current_account
    end

    def move(legacy, canonical)
      trade_ids = account.entries
        .where(source: "kraken", entryable_type: "Trade")
        .joins("INNER JOIN trades ON trades.id = entries.entryable_id")
        .where(trades: { security_id: legacy.id })
        .pluck("trades.id")
      # security_id is checked again in the UPDATE itself, so a trade the user
      # moved to another security since it was selected is left alone.
      moved_trades = trade_ids.any? ? Trade.where(id: trade_ids, security_id: legacy.id).update_all(security_id: canonical.id, updated_at: Time.current) : 0

      legacy_code = legacy.ticker.delete_prefix(KrakenAccount::SecurityResolver::TICKER_PREFIX)
      canonical_code = canonical.ticker.delete_prefix(KrakenAccount::SecurityResolver::TICKER_PREFIX)
      legacy_prefix = "kraken_#{legacy_code}_"

      snapshot_holdings(legacy, legacy_prefix).find_each do |holding|
        move_holding(holding, legacy, canonical, legacy_prefix, "kraken_#{canonical_code}_")
      end

      if moved_trades.positive?
        Rails.logger.info "KrakenAccount::LegacySecurityReconciler - moved #{moved_trades} trades from #{legacy.ticker} to #{canonical.ticker}"
      end
    end

    # Moves one snapshot to the canonical security's provider identity: its
    # external_id always (the next sync then updates this row instead of
    # importing a second one), its security unless the user locked it.
    #
    # A cost basis the user locked is never touched, and a security the user
    # locked (a remap) stays; only the provider's side of the row moves.
    def move_holding(holding, legacy, canonical, legacy_prefix, canonical_prefix)
      # Read the row again under a lock: the user may have changed it since the
      # batch was selected.
      holding.lock!
      return unless kraken_owned?(holding)
      return unless holding.external_id.to_s.start_with?(legacy_prefix)
      return unless holding.security_id == legacy.id || holding.provider_security_id == legacy.id

      user_locked = holding.cost_basis_locked? || holding.security_locked?
      move_security = !holding.security_locked? && holding.security_id == legacy.id
      new_external_id = canonical_prefix + holding.external_id.delete_prefix(legacy_prefix)

      conflict = conflicting_holding(holding, canonical, new_external_id, move_security)
      if conflict
        conflict.lock!
        unless kraken_owned?(conflict)
          # Another provider's row, or one the user entered: neither is ours to
          # replace, so both stay as they are.
          log_conflict(holding, conflict, "it belongs to another source")
          @kept_positions << [ conflict.security_id, conflict.date ]
          return
        end

        unless same_coin?(conflict, legacy, canonical, legacy_prefix, canonical_prefix)
          # Another Kraken coin the user remapped to the canonical security is
          # a different position, so neither row replaces the other.
          log_conflict(holding, conflict, "it is another Kraken coin's row")
          @kept_positions << [ conflict.security_id, conflict.date ]
          return
        end

        if !user_locked
          # The same day's reading under the canonical security is the newer
          # one: the legacy row goes.
          holding.delete
          return
        elsif !(conflict.cost_basis_locked? || conflict.security_locked?)
          # The legacy row carries the user's locks and the canonical one is a
          # plain reading of the same position: keep the user's row, with the
          # newer of the two readings. Past days are never imported again, so
          # a reading dropped here would be lost for good.
          newer_reading = reading_of(conflict) if conflict.updated_at > holding.updated_at
          conflict.delete
        else
          log_conflict(holding, conflict, "both rows are locked")
          return
        end
      end

      # updated_at is kept: discard_overtaken_snapshots compares it with the
      # day's trades, and a moved snapshot is no newer than it was.
      changes = { external_id: new_external_id }
      changes.merge!(newer_reading) if newer_reading
      changes[:provider_security_id] = canonical.id if holding.provider_security_id == legacy.id
      changes[:security_id] = canonical.id if move_security
      holding.update_columns(changes)
    end

    # The row the move would collide with: the account's same-day holding under
    # the canonical security (one security per day and currency), or the row
    # that already has the new external_id.
    def conflicting_holding(holding, canonical, new_external_id, move_security)
      scope = account.holdings.where.not(id: holding.id)
      by_id = scope.find_by(external_id: new_external_id)
      return by_id if by_id
      return unless move_security

      scope.find_by(security_id: canonical.id, date: holding.date, currency: holding.currency)
    end

    # The provider's side of a snapshot: what it held, at what price, and when
    # that was read. The user's cost basis and security are not part of it.
    def reading_of(holding)
      {
        qty: holding.qty,
        price: holding.price,
        amount: holding.amount,
        price_at_parity: holding.price_at_parity,
        updated_at: holding.updated_at
      }
    end

    # A row of the same coin: Kraken's identity for it is the legacy or the
    # canonical security, whatever security the user shows it under.
    def same_coin?(row, legacy, canonical, legacy_prefix, canonical_prefix)
      [ legacy.id, canonical.id ].include?(row.provider_security_id) ||
        row.external_id.to_s.start_with?(legacy_prefix, canonical_prefix)
    end

    def kraken_owned?(holding)
      provider_id = kraken_account.account_provider&.id
      provider_id.present? && holding.account_provider_id == provider_id &&
        holding.external_id.to_s.start_with?("kraken_")
    end

    def log_conflict(holding, conflict, reason)
      Rails.logger.warn "KrakenAccount::LegacySecurityReconciler - kept holding #{holding.id} on its legacy security: " \
        "holding #{conflict.id} for #{holding.date} would collide and #{reason}"
    end

    def snapshot_holdings(legacy, legacy_prefix)
      account.holdings
        .where(account_provider_id: kraken_account.account_provider&.id)
        .where("external_id LIKE ?", "#{ActiveRecord::Base.sanitize_sql_like(legacy_prefix)}%")
        .where("holdings.security_id = :id OR holdings.provider_security_id = :id", id: legacy.id)
    end
end
