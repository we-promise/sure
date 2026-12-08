require "test_helper"

class PluggyAccount::Investments::FixedIncomePricerTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = pluggy_items(:one)
    @container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL")
    @account = @pluggy_item.family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: @account, provider: @container)
    @container.update!(raw_holdings_payload: [
      { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL" },
      { "id" => "inv-stock", "code" => "PETR4", "name" => "Petrobras", "type" => "EQUITY", "currencyCode" => "BRL" }
    ])
    @security = Security.create!(ticker: "INV-CDB", name: "CDB Banco", offline: true)
    @account.entries.create!(name: "CDB Banco", date: Date.new(2026, 1, 1), amount: 1000, currency: "BRL", source: "pluggy", external_id: "buy-1",
                             entryable: Trade.new(security: @security, qty: 1000, price: 1.0, currency: "BRL"))
    @account.holdings.create!(security: @security, date: Date.new(2026, 1, 11), qty: 1000, price: 1.1, amount: 1100, currency: "BRL",
                              account_provider: @container.account_provider)
  end

  test "fills each day between known prices at the constant daily rate that joins them" do
    written = PluggyAccount::Investments::FixedIncomePricer.new(@container).price

    assert_equal 9, written
    prices = Security::Price.where(security: @security).order(:date)
    assert_equal (Date.new(2026, 1, 2)..Date.new(2026, 1, 10)).to_a, prices.map(&:date)
    assert prices.all?(&:carried_forward), "estimates, not quotes"
    assert_in_delta 1.1**(5.0 / 10), prices.find_by(date: Date.new(2026, 1, 6)).price, 0.0001
    assert prices.map(&:price).each_cons(2).all? { |a, b| b > a }
  end

  test "a real quote is kept and counts as a known price" do
    Security::Price.create!(security: @security, date: Date.new(2026, 1, 6), price: 1.2, currency: "BRL", carried_forward: false)

    PluggyAccount::Investments::FixedIncomePricer.new(@container).price

    assert_equal 1.2, Security::Price.find_by(security: @security, date: Date.new(2026, 1, 6)).price
    assert_in_delta 1.2**(1.0 / 5), Security::Price.find_by(security: @security, date: Date.new(2026, 1, 2)).price, 0.0001
  end

  test "investments other than fixed income are left to market prices" do
    PluggyAccount::Investments::FixedIncomePricer.new(@container).price

    assert_not Security.where(ticker: "PETR4").joins(:prices).exists?
  end

  test "a position bought before Pluggy's history starts from its purchase" do
    bond = Security.create!(ticker: "INV-BOND", name: "Tesouro", offline: true)
    @container.update!(raw_holdings_payload: [
      { "id" => "inv-bond", "name" => "Tesouro", "type" => "FIXED_INCOME", "subtype" => "TREASURY",
        "purchaseDate" => "2026-01-01T00:00:00.000Z", "quantity" => 2, "amountOriginal" => 200 }
    ])
    @account.holdings.create!(security: bond, date: Date.new(2026, 1, 5), qty: 2, price: 104, amount: 208, currency: "BRL",
                              account_provider: @container.account_provider)

    PluggyAccount::Investments::FixedIncomePricer.new(@container).price

    prices = Security::Price.where(security: bond).order(:date)
    assert_equal (Date.new(2026, 1, 2)..Date.new(2026, 1, 4)).to_a, prices.map(&:date)
    assert_in_delta 100 * 1.04**(1.0 / 4), prices.first.price, 0.0001
  end

  test "a day that gets a known price drops the estimate an earlier sync wrote" do
    PluggyAccount::Investments::FixedIncomePricer.new(@container).price
    assert Security::Price.exists?(security: @security, date: Date.new(2026, 1, 6), carried_forward: true)

    @account.entries.create!(name: "CDB Banco", date: Date.new(2026, 1, 6), amount: 108, currency: "BRL", source: "pluggy", external_id: "buy-2",
                             entryable: Trade.new(security: @security, qty: 100, price: 1.08, currency: "BRL"))
    PluggyAccount::Investments::FixedIncomePricer.new(@container).price

    assert_not Security::Price.exists?(security: @security, date: Date.new(2026, 1, 6))
  end
end
