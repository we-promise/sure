# frozen_string_literal: true

class CoinstatsAccount::HoldingsProcessor
  # How far rounding to the column may move a cost basis, as a share of it.
  MAX_COST_BASIS_ROUNDING = BigDecimal("0.01")

  def initialize(coinstats_account)
    @coinstats_account = coinstats_account
  end

  def process
    return unless account&.crypto?

    coinstats_account.exchange_portfolio_account? ? process_exchange_portfolio_holdings : process_single_asset_holding
  end

  private
    attr_reader :coinstats_account

    def account
      coinstats_account.current_account
    end

    def account_provider
      coinstats_account.account_provider
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def process_single_asset_holding
      return if coinstats_account.fiat_asset?

      quantity = coinstats_account.asset_quantity
      return close_single_asset_holding if quantity.zero?

      security = resolve_security(coinstats_account.asset_symbol, coinstats_account.asset_name)
      return unless security

      cost_basis = storable_cost_basis(coinstats_account.average_buy_price) unless coinstats_account.average_buy_outgrown?
      holding = import_adapter.import_holding(
        security: wallet_coin_security(security),
        quantity: quantity.abs,
        amount: coinstats_account.inferred_current_balance,
        currency: coinstats_account.inferred_currency,
        date: holding_date,
        price: coinstats_account.asset_price,
        cost_basis: cost_basis,
        external_id: single_asset_external_id,
        account_provider_id: account_provider&.id,
        source: "coinstats",
        delete_future_holdings: false
      )
      forget_provider_cost_basis(holding) if cost_basis.nil?
      holding
    end

    # An import without a cost leaves the holding's as it is, so a cost CoinStats reported
    # earlier in the day and no longer does has to be taken off here. In one statement, so
    # that a cost the user sets in the meantime stays.
    def forget_provider_cost_basis(holding)
      return unless holding&.cost_basis_source == "provider" && holding.account_provider_id == account_provider&.id

      account.holdings.where(id: holding.id, cost_basis_source: "provider", cost_basis_locked: false)
        .update_all(cost_basis: nil, cost_basis_source: nil, updated_at: Time.current)
    end

    # A coin that can't share the security of its symbol is reported under one of its own
    # once CoinstatsAccount::PriceHistory has given it one.
    def wallet_coin_security(shared_security)
      own_security = Security.find_by(ticker: coinstats_account.own_security_ticker(shared_security))
      return shared_security unless own_security && account.holdings.exists?(provider_security: own_security)

      own_security
    end

    # The last quantity reported counts as today's, so a position that is gone has to be
    # reported once more, as empty.
    def close_single_asset_holding
      return if account_provider.blank?

      last_holding = account.holdings.where(account_provider_id: account_provider.id).order(:date).last
      return if last_holding.nil? || last_holding.qty.zero?

      import_adapter.import_holding(
        security: last_holding.provider_security || last_holding.security,
        quantity: 0,
        amount: 0,
        currency: last_holding.currency,
        date: holding_date,
        price: 0,
        external_id: single_asset_external_id,
        account_provider_id: account_provider.id,
        source: "coinstats",
        delete_future_holdings: false
      )
    end

    # A coin worth a fraction of a cent can lose much of its price to the column's four
    # decimals, and the gain shown would be wrong by as much. Such a cost counts as unknown.
    def storable_cost_basis(cost)
      return if cost.nil?

      stored = cost.round(Holding.columns_hash["cost_basis"].scale)
      cost if (stored - cost).abs <= cost.abs * MAX_COST_BASIS_ROUNDING
    end

    def process_exchange_portfolio_holdings
      return if account_provider.blank?

      active_coins = coinstats_account.portfolio_non_fiat_coins.reject { |coin| coinstats_account.asset_quantity(coin).zero? }
      target_currency = coinstats_account.inferred_currency
      cleanup_stale_holdings!(active_coins.map { |coin| portfolio_external_id(coin) })

      active_coins.each do |coin|
        security = resolve_security(asset_symbol(coin), asset_name(coin))
        next unless security

        quantity = coinstats_account.asset_quantity(coin).abs
        next if quantity.zero?

        import_adapter.import_holding(
          security: security,
          quantity: quantity,
          amount: coinstats_account.current_value_for_coin(coin, currency: target_currency),
          currency: target_currency,
          date: holding_date,
          price: coinstats_account.asset_price(coin, currency: target_currency),
          cost_basis: coinstats_account.average_buy_price(coin, currency: target_currency),
          external_id: portfolio_external_id(coin),
          account_provider_id: account_provider.id,
          source: "coinstats",
          delete_future_holdings: false
        )
      end
    end

    def cleanup_stale_holdings!(external_ids)
      scope = account.holdings.where(account_provider_id: account_provider.id, date: holding_date)

      if external_ids.any?
        scope.where.not(external_id: external_ids).delete_all
      else
        scope.delete_all
      end
    end

    def resolve_security(symbol, name)
      return if symbol.blank?

      ticker = symbol.start_with?("CRYPTO:") ? symbol : "CRYPTO:#{symbol}"
      security = Security::Resolver.new(ticker).resolve
      return unless security

      updates = {}
      updates[:name] = name if security.name.blank? && name.present?
      updates[:offline] = true if security.respond_to?(:offline=) && security.offline != true
      security.update!(updates) if updates.any?
      security
    rescue => e
      Rails.logger.warn("CoinstatsAccount::HoldingsProcessor - Failed to resolve #{symbol}: #{e.class} - #{e.message}")
      nil
    end

    def asset_symbol(payload)
      coinstats_account.asset_symbol(payload)
    end

    def asset_name(payload)
      coinstats_account.asset_name(payload)
    end

    def single_asset_external_id
      "coinstats_holding_#{coinstats_account.account_id}_#{holding_date}"
    end

    def portfolio_external_id(coin_payload)
      coin_payload = coin_payload.to_h.with_indifferent_access
      identifier = coin_payload.dig(:coin, :identifier).presence ||
        coin_payload.dig(:coin, :symbol).presence ||
        coin_payload[:coinId].presence ||
        coin_payload[:symbol].presence

      "coinstats_holding_#{coinstats_account.account_id}_#{identifier}_#{holding_date}"
    end

    def holding_date
      Date.current
    end
end
