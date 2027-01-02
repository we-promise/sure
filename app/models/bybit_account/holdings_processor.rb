# frozen_string_literal: true

# Writes today's holdings snapshot for a Bybit account, one per priced coin,
# in the family currency. Fiat on the exchange is cash, not a position, and a
# coin with no price is left out until one is found.
class BybitAccount::HoldingsProcessor
  def initialize(bybit_account)
    @bybit_account = bybit_account
  end

  def process
    return unless account&.accountable_type == "Crypto"

    (bybit_account.raw_payload&.dig("assets") || []).each { |asset| process_asset(asset) }
  end

  # A snapshot is dated the day it is taken and shadows that day's calculated
  # holdings. Once the day is over it is never rewritten, so a trade made later
  # that day would be missing from it for good, while the cash the trade moved
  # is not. Such a snapshot row is dropped, and the day is calculated from the
  # trades instead -- the fix Kraken needed in #6382.
  #
  # Only the row of the security that moved goes, and only once the move is in
  # the account as a trade: run after the history is imported.
  def discard_overtaken_snapshots
    return unless account&.accountable_type == "Crypto" && bybit_account.account_provider

    snapshots = snapshot_holdings.where(date: ...Date.current).to_a
    return if snapshots.empty?

    last_move = last_move_by_security_and_date(snapshots.map(&:date).uniq)
    overtaken_ids = snapshots.filter_map do |holding|
      moved_at = last_move[[ holding.security_id, holding.date ]]
      holding.id if moved_at && holding.updated_at < moved_at
    end
    return if overtaken_ids.empty?

    # The guards are applied again: a row locked since it was read is kept.
    snapshot_holdings.where(id: overtaken_ids).delete_all
  end

  private

    attr_reader :bybit_account

    def account
      bybit_account.current_account
    end

    def process_asset(asset)
      symbol = asset["symbol"]
      quantity = asset["balance"].to_d
      price_usd = asset["price_usd"]
      return if symbol.blank? || quantity.zero? || price_usd.blank? || BybitAccount.fiat?(symbol)

      security = Onchain::SecurityResolver.resolve(symbol: symbol, canonicalize: false)
      return capture("Bybit coin #{symbol} cannot be tracked as a security") unless security

      price, = bybit_account.usd_to_family(price_usd.to_d)
      amount, = bybit_account.usd_to_family(quantity * price_usd.to_d)

      import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: amount,
        currency: bybit_account.family.currency,
        date: Date.current,
        price: price,
        cost_basis: nil,
        external_id: "bybit_#{symbol}_#{Date.current}",
        account_provider_id: bybit_account.account_provider&.id,
        source: "bybit",
        delete_future_holdings: false
      )
    rescue StandardError => e
      capture("Failed to import the Bybit holding for #{symbol}: #{e.class}: #{e.message}")
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def snapshot_holdings
      account.holdings
        .where(account_provider_id: bybit_account.account_provider&.id)
        .where(cost_basis_locked: false, security_locked: false)
        .where("external_id LIKE ?", "bybit\\_%")
    end

    # The latest time each security's quantity moved on each of the dates,
    # counting only the moves already imported as trade entries.
    def last_move_by_security_and_date(dates)
      move_times = BybitAccount::Processor.move_times_by_external_id(bybit_account)
                                          .select { |_, time| dates.include?(time.to_date) }
      return {} if move_times.empty?

      account.entries
        .where(source: "bybit", entryable_type: "Trade", external_id: move_times.keys)
        .joins("INNER JOIN trades ON trades.id = entries.entryable_id")
        .pluck(:external_id, "trades.security_id")
        .each_with_object({}) do |(external_id, security_id), last_move|
          time = move_times[external_id]
          key = [ security_id, time.to_date ]
          last_move[key] = [ last_move[key], time ].compact.max
        end
    end

    def capture(message)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: message,
        source: self.class.name,
        provider_key: "bybit",
        family: bybit_account.family,
        account_provider: bybit_account.account_provider
      )
    end
end
