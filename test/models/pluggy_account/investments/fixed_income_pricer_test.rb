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
    @scope = @pluggy_item.id.delete("-").first(12).upcase
    @security = Security.create!(ticker: "PLUGGY:INV-CDB:#{@scope}", name: "CDB Banco", offline: true)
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
    bond = Security.create!(ticker: "PLUGGY:INV-BOND:#{@scope}", name: "Tesouro", offline: true)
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

  test "estimates left outside the known prices are removed, and an unchanged series is not written again" do
    assert_equal 9, PluggyAccount::Investments::FixedIncomePricer.new(@container).price
    assert_equal 0, PluggyAccount::Investments::FixedIncomePricer.new(@container).price, "nothing changed"

    # The purchase turns out to have been later: the days before it are no
    # longer between two known prices.
    @account.entries.find_by!(external_id: "buy-1").update!(date: Date.new(2026, 1, 5))
    PluggyAccount::Investments::FixedIncomePricer.new(@container).price

    assert_equal (Date.new(2026, 1, 6)..Date.new(2026, 1, 10)).to_a, Security::Price.where(security: @security).order(:date).pluck(:date)
  end

  test "another family with the same bond, even through the same Pluggy item, gets a security of its own, so neither one's prices move the other's" do
    bond = ->(**terms) { [ { "id" => "inv-shared", "code" => "CDB123", "name" => "CDB Banco", "type" => "FIXED_INCOME", "currencyCode" => "BRL" }.merge(terms.stringify_keys) ] }
    today = Date.new(2026, 1, 11)
    @container.update!(raw_holdings_payload: bond.call(quantity: 1000, value: 1.1, amount: 1100, purchaseDate: "2026-01-01T00:00:00.000Z", amountOriginal: 1000))
    PluggyAccount::Investments::HoldingsProcessor.new(@container, date: today).process
    PluggyAccount::Investments::FixedIncomePricer.new(@container).price
    ours = @account.holdings.find_by!(date: today).security
    prices = -> { Security::Price.where(security: ours).order(:date).pluck(:date, :price, :carried_forward) }
    before = prices.call
    assert_equal 9, before.size

    # The same Item ID, connected by another family: Pluggy's investment id
    # is the same one.
    other_item = PluggyItem.create!(family: families(:empty), name: "Same bank", client_id: "other_client", client_secret: "other_secret", pluggy_item_id: @pluggy_item.pluggy_item_id)
    other_container = other_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{other_item.id}", name: "Investments", account_type: "investment", currency: "BRL")
    other_account = families(:empty).accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: other_account, provider: other_container)
    # Reported by its amount alone, so it is booked as one unit at the whole
    # amount: a unit price nothing like the other family's.
    other_container.update!(raw_holdings_payload: bond.call(amount: 52_000, purchaseDate: "2025-12-01T00:00:00.000Z", quantity: 1, amountOriginal: 50_000))
    PluggyAccount::Investments::HoldingsProcessor.new(other_container, date: today).process
    PluggyAccount::Investments::FixedIncomePricer.new(other_container).price

    theirs = other_account.holdings.find_by!(date: today).security
    assert_not_equal ours, theirs
    assert Security::Price.where(security: theirs).exists?
    assert_equal before, prices.call
    assert_equal "CDB Banco", ours.reload.name
    assert_not Security.exists?(ticker: "CDB123")
  end
end
