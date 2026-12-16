# frozen_string_literal: true

module PluggyAccount::Investments::DataHelpers
  # Pluggy investment types that trade on B3 and have market quotes.
  LISTED_TYPES = %w[EQUITY ETF].freeze
  B3_OPERATING_MIC = "BVMF"

  FIXED_INCOME_TYPE = "FIXED_INCOME"

  # What an investment's security is keyed by. Securities are global, shared
  # by every family, and a fixed-income position's unit prices are its own
  # (FixedIncomePricer estimates them from one holder's trades and
  # positions), so it is keyed by Pluggy's investment id and its connection
  # (#security_scope): it never shares a security with another holder of the
  # same bond, nor with another family that connected the same Pluggy item.
  # Anything else is keyed by its code or ISIN, with the investment id as
  # the fallback.
  def security_key(investment)
    investment = investment.with_indifferent_access
    key =
      if fixed_income?(investment) && investment[:id].present?
        "#{investment[:id]}:#{security_scope}"
      else
        investment[:code].presence || investment[:isin].presence || investment[:id]
      end
    key.to_s.upcase.strip
  end

  # The connection of the Pluggy account being imported, short enough for a
  # ticker.
  def security_scope
    @pluggy_account.pluggy_item_id.to_s.delete("-").first(12)
  end

  def fixed_income?(investment)
    investment.present? && investment["type"].to_s.upcase == FIXED_INCOME_TYPE
  end

  # A listed investment (stock, FII, BDR, ETF) resolves like any provider's
  # ticker, on B3, so it gets market prices. Everything else (fixed income,
  # funds keyed by their CNPJ, pension plans) has no market quote: its
  # security is keyed by #security_key under Pluggy's own prefix, with no
  # exchange, kept offline, and never mistaken for anyone else's security
  # with the same ticker.
  def resolve_security(symbol, symbol_data = {})
    ticker = symbol.to_s.upcase.strip
    return nil if ticker.blank?

    if listed?(symbol_data)
      Security::Resolver.new(ticker, exchange_operating_mic: B3_OPERATING_MIC, country_code: extract_country_code(symbol_data)).resolve
    else
      unlisted_security(ticker, symbol_data)
    end
  end

  def listed?(symbol_data)
    symbol_data.respond_to?(:[]) && (symbol_data["type"] || symbol_data[:type]).to_s.upcase.in?(LISTED_TYPES)
  end

  # Every unlisted Pluggy security has this prefix. A security with the bare
  # ticker and no exchange may be someone else's instrument (a market
  # security, or one another family made by hand): renaming it and taking
  # it offline would change it for every account holding it.
  UNLISTED_TICKER_PREFIX = "PLUGGY:"

  # Securities are global: the savepoint keeps a lost create race from
  # aborting the import transaction around it.
  def unlisted_security(ticker, symbol_data)
    ticker = unlisted_ticker(ticker)
    Security.transaction(requires_new: true) do
      security = Security.find_or_initialize_by_ticker_and_exchange(ticker: ticker, exchange_operating_mic: nil)
      security.name = extract_security_name(symbol_data, ticker)
      security.country_code ||= extract_country_code(symbol_data)
      security.offline = true
      security.save! if security.changed?
      security
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    Security.find_by_ticker_and_exchange(ticker: ticker, exchange_operating_mic: nil, match_blank_mic: true)
  end

  def unlisted_ticker(ticker)
    ticker.start_with?(UNLISTED_TICKER_PREFIX) ? ticker : "#{UNLISTED_TICKER_PREFIX}#{ticker}"
  end

  # The application Pluggy reports on the position itself: its date
  # (purchaseDate, else issueDate, the calendar day as written), units, the
  # amount applied (amountOriginal) and so its unit price. Nil when any of
  # them is missing or zero, as for a position redeemed in full. It starts
  # FixedIncomePricer's prices and the synthetic purchase of a position
  # Pluggy sends no BUY for, so both begin at the same point.
  def reported_purchase(investment)
    investment = investment.with_indifferent_access
    date = Date.iso8601((investment[:purchaseDate] || investment[:issueDate]).to_s[0, 10]) rescue nil
    quantity = investment[:quantity].to_d
    amount = investment[:amountOriginal].to_d
    return if date.nil? || !quantity.positive? || !amount.positive?

    { date:, quantity:, amount:, price: amount / quantity }
  end

  # The name as Pluggy gives it ("CDB - BANCO C6 S.A."), spaces collapsed.
  def extract_security_name(symbol_data, fallback_ticker)
    symbol_data = symbol_data.with_indifferent_access if symbol_data.respond_to?(:with_indifferent_access)
    name = symbol_data[:name] || symbol_data[:description]
    name.is_a?(String) && name.squish.present? ? name.squish : fallback_ticker
  end

  # Pluggy sends the currency as `currencyCode`.
  def extract_country_code(symbol_data)
    symbol_data = symbol_data.with_indifferent_access if symbol_data.respond_to?(:with_indifferent_access)
    currency = symbol_data[:currencyCode] || symbol_data[:currency]
    currency = currency[:code] if currency.is_a?(Hash)
    { "USD" => "US", "CAD" => "CA", "BRL" => "BR" }.fetch(currency.to_s.upcase, nil)
  end
end
