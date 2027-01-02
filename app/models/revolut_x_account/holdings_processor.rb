# frozen_string_literal: true

class RevolutXAccount::HoldingsProcessor
  def initialize(revolut_x_account)
    @revolut_x_account = revolut_x_account
  end

  def process
    return unless account&.accountable_type == "Crypto"

    imported_tickers = crypto_assets.filter_map { |asset| process_asset(asset)&.ticker }
    zero_absent_holdings(imported_tickers)
  end

  # A snapshot shadows its day's calculated holdings and is never rewritten
  # once the day is over, so a trade made after it was taken would be missing
  # from that day for good. Such a row is dropped and the day is calculated
  # from the trades instead, as KrakenAccount::HoldingsProcessor does. Run it
  # after the trades are imported.
  def discard_overtaken_snapshots
    return unless account&.accountable_type == "Crypto" && revolut_x_account.account_provider

    snapshots = snapshot_holdings.where(date: ...Date.current).to_a
    return if snapshots.empty?

    moved_at = last_move_by_security_and_date(snapshots.map(&:date).uniq)
    overtaken_ids = snapshots.filter_map do |holding|
      time = moved_at[[ holding.security_id, holding.date ]]
      holding.id if time && holding.updated_at < time
    end
    # The guards are applied again: a row locked since it was read is kept.
    snapshot_holdings.where(id: overtaken_ids).delete_all
  end

  private

    attr_reader :revolut_x_account

    def snapshot_holdings
      account.holdings
        .where(account_provider_id: revolut_x_account.account_provider.id, cost_basis_locked: false, security_locked: false)
        .where("external_id LIKE ?", "revolut\\_x\\_%")
    end

    # Rewards are left out: they arrive daily and are too small to matter.
    def last_move_by_security_and_date(dates)
      rows = revolut_x_account.raw_transactions_payload.to_h.fetch("transactions", {})

      account.entries.where(source: "revolut_x", entryable_type: "Trade", date: dates).includes(:entryable)
        .each_with_object({}) do |entry, moves|
          row = rows[entry.entryable.extra.dig("revolut_x", "transaction_id")]
          next if row.nil? || row["type"] == "reward"

          key = [ entry.entryable.security_id, entry.date ]
          moves[key] = [ moves[key], Time.zone.at((row["processed_date"] || row["created_date"]).to_i / 1000r) ].compact.max
        end
    end

    def account
      revolut_x_account.current_account
    end

    def currency
      revolut_x_account.revolut_x_item.family.currency
    end

    def crypto_assets
      revolut_x_account.raw_payload.to_h.fetch("assets", []).select { |asset| asset["kind"] == "crypto" }
    end

    # Staked and reserved units are still owned, so the holding is the total.
    # Returns the security when a holding was written, else nil.
    def process_asset(asset)
      symbol = asset["symbol"]
      quantity = asset["total"].to_d
      return if quantity.zero?

      security = Onchain::SecurityResolver.resolve(symbol: symbol, name: asset["name"]) if asset["price_usd"].present?
      unless security
        revolut_x_account.report_unvalued_asset(symbol, source: self.class.name)
        return
      end

      price = Money.new(asset["price_usd"].to_d, "USD").exchange_to(currency).amount

      import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: quantity * price,
        currency: currency,
        date: Date.current,
        price: price,
        cost_basis: nil,
        external_id: "revolut_x_#{symbol}_#{Date.current}",
        account_provider_id: revolut_x_account.account_provider&.id,
        source: "revolut_x",
        delete_future_holdings: false
      )
      security
    end

    # Any coin without a holding written this run (gone from the payload, or
    # held but unpriced) gets a today-dated zero, so its last provider snapshot
    # stops counting while the balance values it at 0.
    def zero_absent_holdings(present_tickers)
      # No assets array means no snapshot, not an empty account.
      return unless revolut_x_account.raw_payload.to_h["assets"].is_a?(Array)

      provider_link = revolut_x_account.account_provider
      return unless provider_link

      held_security_ids = account.holdings.where(account_provider_id: provider_link.id)
        .distinct.pluck(Arel.sql("COALESCE(provider_security_id, security_id)"))

      Security.where(id: held_security_ids).where.not(ticker: present_tickers).find_each do |security|
        import_adapter.import_holding(
          security: security,
          quantity: 0,
          amount: 0,
          currency: currency,
          date: Date.current,
          price: 0,
          cost_basis: nil,
          external_id: "revolut_x_#{security.ticker.delete_prefix(Onchain::SecurityResolver::TICKER_PREFIX)}_#{Date.current}",
          account_provider_id: provider_link.id,
          source: "revolut_x",
          delete_future_holdings: false
        )
      end
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end
end
