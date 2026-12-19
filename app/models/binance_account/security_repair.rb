# frozen_string_literal: true

# Moves what earlier syncs attached to a legacy security (a quoted pair such as
# BNBBRL, or an offline CRYPTO:<symbol> fallback) onto the asset's own security.
#
# Cached trades are never fetched again, and provider holdings keep the
# security they were stored with on every past day, so both are repaired in
# place. Leaving the holdings behind would count the position twice: the next
# reverse sync writes its history under the new security, and nothing removes
# the rows under the old one.
#
# The repair runs in one transaction. A trade moved without the cleanup of its
# old security's holdings would hide that security from a retry, since its
# trades already point at the asset, and leave those holdings counted twice.
class BinanceAccount::SecurityRepair
  # What a user sets when they enter a holding's cost themselves.
  COST_BASIS_LOCK_ATTRIBUTES = %w[
    cost_basis cost_basis_source cost_basis_locked cost_basis_carried
    cost_basis_locked_qty cost_basis_locked_unit_cost cost_basis_locked_at
  ].freeze

  def initialize(binance_account, spot:, futures:, p2p:)
    @binance_account = binance_account
    @spot = spot
    @futures = futures
    @p2p = p2p
    @moves = {}
  end

  def run
    Holding.transaction(requires_new: true) do
      repair_trades
      collect_holding_moves
      @moves.each { |old_security_id, security| move_holdings(old_security_id, security) }
    end
  end

  private
    attr_reader :binance_account

    def account
      binance_account.current_account
    end

    def account_provider_id
      binance_account.account_provider&.id
    end

    def repair_trades
      symbols_by_id = {}
      { "spot" => @spot, "futures" => @futures }.each do |market, pairs|
        pairs.each do |pair, trades|
          quote = BinanceAccount::Processor::TRADE_QUOTE_CURRENCIES.find { |suffix| pair.end_with?(suffix) }
          symbol = quote ? pair.delete_suffix(quote) : pair
          trades.each { |trade| symbols_by_id["binance_#{market}_#{pair}_#{trade['id']}"] = symbol }
        end
      end
      @p2p.each { |trade| symbols_by_id["binance_p2p_#{trade['orderNumber']}"] = trade["asset"] }

      symbols_by_id.keys.each_slice(1000) do |ids|
        account.entries.where(external_id: ids, entryable_type: "Trade")
          .includes(entryable: :security).each do |entry|
            repair_trade(entry, symbols_by_id[entry.external_id])
          end
      end
    end

    def repair_trade(entry, symbol)
      return if symbol.blank? || entry.protected_from_sync?

      old_security = entry.entryable.security
      return unless legacy_security_for?(old_security, symbol)

      # Resolved even when the ticker is already the asset's: that revives an
      # offline fallback, and may pick the asset's priced row over it.
      security = asset_security(symbol)
      return if security.nil? || security.id == old_security.id

      entry.entryable.update!(security: security)
      @moves[old_security.id] = security
    end

    # Provider holdings name their asset in the external id
    # ("binance_<symbol>_<source>_<date>"), so assets without trades are found
    # too.
    def collect_holding_moves
      return if account_provider_id.nil?

      external_ids_by_security = account.holdings
        .where(account_provider_id: account_provider_id, security_locked: false)
        .where.not(security_id: @moves.keys)
        .pluck(:security_id, :external_id)
        .group_by(&:first)

      Security.where(id: external_ids_by_security.keys).find_each do |old_security|
        external_ids = external_ids_by_security[old_security.id].map(&:last).compact
        symbol = symbol_candidates(old_security).find do |candidate|
          external_ids.any? { |id| id.start_with?("binance_#{candidate}_") }
        end
        next if symbol.nil?

        security = asset_security(symbol)
        @moves[old_security.id] = security if security && security.id != old_security.id
      end
    end

    # Provider rows move to the new security. Calculated rows of a security the
    # account no longer trades are dropped, since the next sync calculates that
    # history under the new security, unless they hold a cost the user entered:
    # those move too, as no sync can rebuild it. A row the user tied to its
    # security stays where it is.
    def move_holdings(old_security_id, security)
      rows = account.holdings.where(security_id: old_security_id, security_locked: false)
      provider_rows = account_provider_id ? rows.where(account_provider_id: account_provider_id) : Holding.none
      calculated_rows = rows.where(account_provider_id: nil)

      provider_rows.find_each { |holding| move_holding(holding, old_security_id, security) }
      return if account.trades.where(security_id: old_security_id).exists?

      calculated_rows.with_locked_cost_basis.find_each { |holding| move_holding(holding, old_security_id, security) }
      calculated_rows.with_unlocked_cost_basis.delete_all
    end

    # When the new security already has a row that day, one of the two goes.
    # The one kept is the user's tied row, else the provider's, else the one
    # already there, and it takes over a cost the user entered on the other.
    def move_holding(holding, old_security_id, security)
      target = account.holdings.find_by(security_id: security.id, date: holding.date, currency: holding.currency)

      if target && (target.security_locked? || target.account_provider_id.present? || holding.account_provider_id.nil?)
        carry_cost_basis_lock(from: holding, to: target)
        holding.delete
        return
      end

      if target
        carry_cost_basis_lock(from: target, to: holding)
        target.delete
      end
      attributes = { security: security }
      attributes[:provider_security] = security if holding.provider_security_id == old_security_id
      holding.update!(attributes)
    end

    def carry_cost_basis_lock(from:, to:)
      return unless from.cost_basis_locked? && !to.cost_basis_locked?

      to.update!(from.slice(*COST_BASIS_LOCK_ATTRIBUTES))
    end

    def legacy_security_for?(security, symbol)
      security.present? && symbol_candidates(security).include?(symbol)
    end

    # "CRYPTO:<symbol>" is the asset itself; anything else is read as a pair.
    def symbol_candidates(security)
      [
        security.ticker.to_s.upcase.delete_prefix(Provider::BinancePublic::CRYPTO_PREFIX),
        Provider::BinancePublic.parse_ticker(security.ticker)&.dig(:base)
      ].compact.uniq
    end

    def asset_security(symbol)
      BinanceAccount::SecurityResolver.resolve("CRYPTO:#{symbol}", symbol, binance_account: binance_account)
    end
end
