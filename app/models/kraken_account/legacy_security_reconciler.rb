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
# Only this account's Kraken records move. Trades and holdings of other
# integrations, and holdings the user has locked, are left as they are.
class KrakenAccount::LegacySecurityReconciler
  def initialize(kraken_account)
    @kraken_account = kraken_account
  end

  def reconcile
    return if account.nil?

    KrakenAccount::SecurityResolver.coexisting_legacy_securities.each do |canonical, legacy|
      Account.transaction { move(legacy, canonical) }
    end
  rescue StandardError => e
    Rails.logger.error "KrakenAccount::LegacySecurityReconciler - error: #{e.message}"
    nil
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
      Trade.where(id: trade_ids).update_all(security_id: canonical.id, updated_at: Time.current) if trade_ids.any?

      legacy_code = legacy.ticker.delete_prefix(KrakenAccount::SecurityResolver::TICKER_PREFIX)
      canonical_code = canonical.ticker.delete_prefix(KrakenAccount::SecurityResolver::TICKER_PREFIX)

      # updated_at is kept: discard_overtaken_snapshots compares it with the
      # day's trades, and a moved snapshot is no newer than it was.
      snapshot_holdings.where(security_id: legacy.id).find_each do |holding|
        # A snapshot of the same day under the canonical security is the newer
        # reading of the same position: the legacy one goes.
        if account.holdings.exists?(security_id: canonical.id, date: holding.date, currency: holding.currency)
          holding.delete
          next
        end

        holding.update_columns(
          security_id: canonical.id,
          provider_security_id: (holding.provider_security_id == legacy.id ? canonical.id : holding.provider_security_id),
          external_id: holding.external_id.sub(/\Akraken_#{Regexp.escape(legacy_code)}_/, "kraken_#{canonical_code}_")
        )
      end

      if trade_ids.any?
        Rails.logger.info "KrakenAccount::LegacySecurityReconciler - moved #{trade_ids.size} trades from #{legacy.ticker} to #{canonical.ticker}"
      end
    end

    def snapshot_holdings
      account.holdings
        .where(account_provider_id: kraken_account.account_provider&.id)
        .where(cost_basis_locked: false, security_locked: false)
        .where("external_id LIKE ?", "kraken\\_%")
    end
end
