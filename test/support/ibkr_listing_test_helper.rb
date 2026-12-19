# Builds an IBKR-linked account and the report rows and stored history the
# listing-exchange tests share.
module IbkrListingTestHelper
  def setup_ibkr_account
    @family = families(:empty)
    @account = @family.accounts.create!(
      name: "IBKR Brokerage", balance: 0, cash_balance: 0, currency: "USD",
      accountable: Investment.new(subtype: "brokerage")
    )
    @ibkr_account = @family.ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123").ibkr_accounts.create!(
      name: "Main", ibkr_account_id: "U1234567", currency: "USD", report_date: Date.new(2026, 5, 8)
    )
    @ibkr_account.ensure_account_provider!(@account)
  end

  def position(symbol, conid, listing_exchange, currency: "USD")
    {
      "asset_category" => "STK", "conid" => conid, "symbol" => symbol, "listing_exchange" => listing_exchange,
      "position" => "10", "mark_price" => "230.00", "cost_basis_price" => "300.00", "currency" => currency,
      "fx_rate_to_base" => "1", "side" => "Long", "report_date" => "2026-05-08"
    }
  end

  def trade_row(symbol, conid, trade_id, listing_exchange: nil, currency: "USD")
    {
      "asset_category" => "STK", "symbol" => symbol, "conid" => conid, "trade_id" => trade_id,
      "transaction_id" => "#{trade_id}a", "quantity" => "1", "trade_price" => "300", "currency" => currency,
      "fx_rate_to_base" => "1", "buy_sell" => "BUY", "trade_date" => "2026-03-02", "listing_exchange" => listing_exchange
    }.compact
  end

  def dividend_row(conid, currency: "USD")
    {
      "transaction_id" => "4002", "type" => "Dividends", "amount" => "2.50", "currency" => currency,
      "fx_rate_to_base" => "1", "report_date" => "2026-05-08", "conid" => conid
    }
  end

  def ibkr_trade_on(security, trade_id, currency: "USD")
    @account.entries.create!(
      date: Date.new(2026, 3, 2), amount: 300, currency: currency, name: "Buy 1 #{security.ticker}",
      source: "ibkr", external_id: "ibkr_trade_#{trade_id}",
      entryable: Trade.new(security: security, qty: 1, price: 300, currency: currency)
    )
  end

  def ibkr_holding_on(security, date, conid: "265681", currency: "USD")
    @account.holdings.create!(
      security: security, provider_security: security, account_provider_id: @ibkr_account.account_provider.id,
      date: date, qty: 1, price: 1, amount: 1, currency: currency,
      external_id: [ "ibkr", @ibkr_account.ibkr_account_id, conid, date, currency ].join("_")
    )
  end

  def other_provider_holding_on(security, date)
    provider = AccountProvider.new(account: @account, provider_type: "SnaptradeAccount", provider_id: SecureRandom.uuid)
    provider.save!(validate: false)
    @account.holdings.create!(security: security, account_provider_id: provider.id, date: date, qty: 1, price: 1, amount: 1, currency: "USD")
  end
end
