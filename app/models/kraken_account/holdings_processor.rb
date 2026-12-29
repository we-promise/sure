# frozen_string_literal: true

class KrakenAccount::HoldingsProcessor
  include KrakenAccount::UsdConverter

  # Ledger types whose crypto rows are imported as trades that change how much
  # of an asset the account holds. Staking rewards and wallet transfers are left
  # out: they arrive every day, and are too small or net to zero.
  QUANTITY_MOVING_LEDGER_TYPES = %w[spend receive deposit withdrawal].freeze

  # skip_positions: [security_id, date] pairs not to import, because the row
  # there belongs to another source and a Kraken row of the same position is
  # still kept on a legacy security (see LegacySecurityReconciler).
  def initialize(kraken_account, skip_positions: [])
    @kraken_account = kraken_account
    @skip_positions = Array(skip_positions)
  end

  def process
    return unless account&.accountable_type == "Crypto"

    positions.each { |asset| process_asset(asset) }
  rescue StandardError => e
    Rails.logger.error "KrakenAccount::HoldingsProcessor - error: #{e.message}"
    nil
  end

  # A snapshot is dated the day it is taken and shadows that day's calculated
  # holdings. Once the day is over it is never rewritten, so a trade made later
  # that day would be missing from it for good, while the cash the trade moved
  # is not: the day shows the cash gone and nothing bought. Such a snapshot row
  # is dropped, and the day is calculated from the trades instead.
  #
  # Only the row of the security that moved goes, and only once the move is in
  # the account as a trade: run after the trades and the ledger are imported.
  def discard_overtaken_snapshots
    return unless account&.accountable_type == "Crypto" && kraken_account.account_provider

    snapshots = snapshot_holdings.where(date: ...Date.current).to_a
    return if snapshots.empty?

    last_move = last_move_by_security_and_date(snapshots.map(&:date).uniq)
    overtaken_ids = snapshots.filter_map do |holding|
      moved_at = last_move[[ holding.security_id, holding.date ]]
      holding.id if moved_at && holding.updated_at < moved_at
    end
    return if overtaken_ids.empty?

    # The guards are applied again: a row locked since it was read is kept.
    discarded = snapshot_holdings.where(id: overtaken_ids).delete_all
    Rails.logger.info "KrakenAccount::HoldingsProcessor - discarded #{discarded} snapshot holdings taken before a later trade that day"
  rescue StandardError => e
    Rails.logger.error "KrakenAccount::HoldingsProcessor - snapshot cleanup failed: #{e.message}"
    nil
  end

  private

    attr_reader :kraken_account

    def snapshot_holdings
      account.holdings
        .where(account_provider_id: kraken_account.account_provider&.id)
        .where(cost_basis_locked: false, security_locked: false)
        .where("external_id LIKE ?", "kraken\\_%")
    end

    # The latest time each security's quantity moved on each of the dates,
    # counting only the moves already imported as trade entries.
    def last_move_by_security_and_date(dates)
      move_times = quantity_move_times_by_external_id.select { |_, time| dates.include?(time.to_date) }
      return {} if move_times.empty?

      account.entries
        .where(source: "kraken", entryable_type: "Trade", external_id: move_times.keys)
        .joins("INNER JOIN trades ON trades.id = entries.entryable_id")
        .pluck(:external_id, "trades.security_id")
        .each_with_object({}) do |(external_id, security_id), last_move|
          time = move_times[external_id]
          key = [ security_id, time.to_date ]
          last_move[key] = [ last_move[key], time ].compact.max
        end
    end

    # The time of each trade and quantity-moving ledger row, keyed by the
    # external_id its entry is imported under.
    def quantity_move_times_by_external_id
      payload = kraken_account.raw_transactions_payload || {}
      times = {}

      (payload["trades"] || {}).each do |txid, trade|
        times["kraken_trade_#{txid}"] = Time.zone.at(trade["time"].to_d) if trade["time"].present?
      end
      (payload["ledgers"] || {}).each do |ledger_id, ledger|
        next unless QUANTITY_MOVING_LEDGER_TYPES.include?(ledger["type"].to_s.downcase)

        times["kraken_ledger_#{ledger_id}"] = Time.zone.at(ledger["time"].to_d) if ledger["time"].present?
      end

      times
    end

    def target_currency
      kraken_account.kraken_item&.family&.currency
    end

    def account
      kraken_account.current_account
    end

    def raw_assets
      kraken_account.raw_payload&.dig("assets") || []
    end

    def positions
      priced = raw_assets.select { |asset| (asset["price_usd"] || asset[:price_usd]).present? }

      priced.group_by { |asset| KrakenAccount::SecurityResolver.canonical_asset(asset["symbol"] || asset[:symbol]) }.map do |canonical, assets|
        next assets.first if assets.one?

        balance = assets.sum { |asset| balance_of(asset) }
        value = assets.sum { |asset| balance_of(asset) * price_of(asset) }

        {
          "symbol" => canonical,
          "balance" => balance.to_s("F"),
          "price_usd" => (balance.zero? ? price_of(assets.first) : value / balance).to_s("F"),
          "source" => "spot"
        }
      end
    end

    def balance_of(asset)
      (asset["balance"] || asset[:balance] || 0).to_d
    end

    def price_of(asset)
      (asset["price_usd"] || asset[:price_usd]).to_d
    end

    def process_asset(asset)
      symbol = asset["symbol"] || asset[:symbol]
      price_symbol = asset["price_symbol"] || asset[:price_symbol] || symbol
      total = (asset["balance"] || asset[:balance] || 0).to_d
      price_usd = asset["price_usd"] || asset[:price_usd]
      source = asset["source"] || asset[:source] || "spot"

      return if symbol.blank? || total.zero? || price_usd.blank?

      # Fiat at the exchange is cash, not a position. Held as a holding it is
      # valued twice -- once here and once as the cash the ledger already moved --
      # and it can never be reversed into history, because no trade ever moves it.
      return if KrakenAccount::FIAT_CURRENCIES.include?(
        KrakenAccount::SecurityResolver.canonical_asset(symbol)
      )

      security = resolve_security(symbol)
      return unless security

      if @skip_positions.include?([ security.id, Date.current ])
        Rails.logger.warn "KrakenAccount::HoldingsProcessor - skipped #{symbol}: today's #{security.ticker} row belongs to another source"
        return
      end

      if foreign_row_on_renamed_security?(symbol, security)
        Rails.logger.warn "KrakenAccount::HoldingsProcessor - skipped #{symbol}: today's #{security.ticker} row is not this coin's Kraken row"
        return
      end

      amount_usd = total * price_usd.to_d
      amount, amount_stale, amount_rate_date = convert_from_usd(amount_usd, date: Date.current)
      price, price_stale, price_rate_date = convert_from_usd(price_usd.to_d, date: Date.current)
      log_stale_rate(symbol, "amount", amount_rate_date) if amount_stale
      log_stale_rate(symbol, "price", price_rate_date) if price_stale

      import_adapter.import_holding(
        security: security,
        quantity: total,
        amount: amount,
        currency: target_currency,
        date: Date.current,
        price: price,
        cost_basis: nil,
        external_id: "kraken_#{symbol}_#{source}_#{Date.current}",
        account_provider_id: kraken_account.account_provider&.id,
        source: "kraken",
        delete_future_holdings: false
      )
    rescue StandardError => e
      Rails.logger.error "KrakenAccount::HoldingsProcessor - failed asset symbol=#{symbol.presence || "unknown"}: #{e.message}"
    end

    # A coin whose code changed (NANO, now XNO) used to land on a security of
    # its own, so a row already kept under the new one today was never in its
    # way: one the user entered, another provider's, or another Kraken coin
    # remapped there. The import adapter adopts an unowned row it collides
    # with, so such a row is left alone here instead of being taken over.
    def foreign_row_on_renamed_security?(symbol, security)
      canonical = KrakenAccount::SecurityResolver.canonical_asset(symbol)
      legacies = KrakenAccount::SecurityResolver::LEGACY_TICKERS[canonical]
      return false if legacies.blank?

      row = account.holdings.find_by(security: security, date: Date.current, currency: target_currency)
      return false if row.nil?

      provider_id = kraken_account.account_provider&.id
      this_coin = row.provider_security_id == security.id ||
        [ canonical, *legacies ].any? { |code| row.external_id.to_s.start_with?("kraken_#{code}_") }
      !(provider_id.present? && row.account_provider_id == provider_id && this_coin)
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def resolve_security(symbol)
      KrakenAccount::SecurityResolver.resolve(symbol)
    end

    def log_stale_rate(symbol, field, rate_date)
      Rails.logger.warn(
        "KrakenAccount::HoldingsProcessor - stale FX rate for #{field} symbol=#{symbol} rate_date=#{rate_date || "unknown"}"
      )
    end
end
