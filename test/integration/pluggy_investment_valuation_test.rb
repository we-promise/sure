# frozen_string_literal: true

require "test_helper"

# A CDB bought through the checking account, synced and materialized end to
# end: the importer, the holdings, movements and fixed-income prices, the
# transfer matching and the balance materializers all run, stubbed only at
# the Pluggy API. What is asserted is the result a user reads, the daily
# balance series of the two accounts.
class PluggyInvestmentValuationTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  TODAY = Date.new(2026, 7, 21)
  APPLIED_ON = TODAY - 10

  setup do
    travel_to TODAY.in_time_zone.change(hour: 12)
    @family = families(:empty)
    @pluggy_item = PluggyItem.create!(family: @family, name: "Banco", client_id: "test_client", client_secret: "test_secret", pluggy_item_id: "item-valuation")

    @checking = @family.accounts.create!(name: "Conta", balance: 0, currency: "BRL", accountable: Depository.new)
    AccountProvider.create!(account: @checking, provider: @pluggy_item.pluggy_accounts.create!(account_id: "bank-1", name: "Conta", currency: "BRL"))
    @investment = @family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investimentos", account_type: "investment", currency: "BRL")
    AccountProvider.create!(account: @investment, provider: container)

    @provider = provider = stub("PluggyProvider")
    provider.stubs(:get_item).returns({ "connector" => { "name" => "Banco" } })
    provider.stubs(:get_accounts).returns([
      { "id" => "bank-1", "type" => "BANK", "subtype" => "CHECKING_ACCOUNT", "name" => "Conta", "balance" => 4000.0, "currencyCode" => "BRL" }
    ])
    provider.stubs(:get_account_transactions).with(account_id: "bank-1", date_from: nil).returns([
      { "id" => "tx-salary", "amount" => 5000.0, "status" => "POSTED", "date" => (APPLIED_ON - 5).iso8601, "currencyCode" => "BRL", "description" => "Salário" },
      { "id" => "tx-application", "amount" => -1000.0, "status" => "POSTED", "date" => APPLIED_ON.iso8601, "currencyCode" => "BRL", "description" => "Aplicação CDB",
        "category" => "Fixed income", "categoryId" => "03020000" }
    ])
    # Ten days on, each of the 1,000 units bought at 1.00 is worth 1.10.
    provider.stubs(:get_investments).returns([
      { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL",
        "quantity" => 1000, "value" => 1.1, "amount" => 1100.0, "amountOriginal" => 1000.0, "purchaseDate" => "#{APPLIED_ON.iso8601}T00:00:00.000Z" }
    ])
    provider.stubs(:get_investment_transactions).with(investment_id: "inv-cdb", date_from: nil).returns([
      { "id" => "mov-buy", "type" => "BUY", "movementType" => "CREDIT", "date" => "#{APPLIED_ON.iso8601}T00:00:00.000Z",
        "quantity" => 1000, "value" => 1.0, "amount" => 1000.0 }
    ])
    PluggyItem.any_instance.stubs(:pluggy_provider).returns(provider)
  end

  test "a CDB's first sync values every day since its purchase, and applying the money leaves net worth where it was" do
    perform_enqueued_jobs { @pluggy_item.syncs.create!.perform }

    assert_equal "good", @pluggy_item.reload.status

    invested = (APPLIED_ON..TODAY).map { |date| balance_on(@investment, date) }
    assert_in_delta 1000, invested.first, 0.01, "the day it was bought it is worth what was applied"
    assert_in_delta 1100, invested.last, 0.01, "today it is worth what Pluggy reports"
    # No day carries the whole gain, the first sync's day least of all: each
    # day grows on the one before at the rate that joins the two known prices.
    daily_rate = 1.1**(1.0 / 10)
    invested.each_cons(2) { |before, after| assert_in_delta daily_rate, after / before, 0.0001 }
    assert_equal 0, balance_on(@investment, APPLIED_ON - 1)

    net_worth = ->(date) { balance_on(@checking, date) + balance_on(@investment, date) }
    assert_in_delta 5000, net_worth.call(APPLIED_ON - 1), 0.01
    assert_in_delta 5000, net_worth.call(APPLIED_ON), 0.01, "checking goes down by what the investment goes up by"
    assert_in_delta 5100, net_worth.call(TODAY), 0.01

    contribution = @investment.entries.find_by!(source: "pluggy", external_id: "mov-buy:in").entryable
    application = @checking.entries.find_by!(source: "pluggy", external_id: "tx-application").entryable
    transfer = contribution.transfer_as_inflow
    assert_equal application, transfer&.outflow_transaction, "the application and its contribution are one transfer"
    assert transfer.confirmed?, "linked by the sync itself, with nothing left for the user to confirm"
  end

  test "the next day's sync keeps one transfer, zero cash, and re-estimates only up to the new price" do
    perform_enqueued_jobs { @pluggy_item.syncs.create!.perform }
    @investment.entries.find_by!(source: "pluggy", external_id: "mov-buy:in").update!(notes: "CDB do mês")

    travel_to (TODAY + 1).in_time_zone.change(hour: 12)
    @provider.stubs(:get_account_transactions).returns([])
    @provider.stubs(:get_investments).returns([
      { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL",
        "quantity" => 1000, "value" => 1.111, "amount" => 1111.0, "amountOriginal" => 1000.0, "purchaseDate" => "#{APPLIED_ON.iso8601}T00:00:00.000Z" }
    ])
    @provider.stubs(:get_investment_transactions).returns([
      { "id" => "mov-buy", "type" => "BUY", "movementType" => "CREDIT", "date" => "#{APPLIED_ON.iso8601}T00:00:00.000Z",
        "quantity" => 1000, "value" => 1.0, "amount" => 1000.0 }
    ])

    assert_no_difference [ "Transfer.count", -> { @investment.entries.where(source: "pluggy").count } ] do
      perform_enqueued_jobs { @pluggy_item.syncs.create!.perform }
    end

    assert_equal "good", @pluggy_item.reload.status
    assert_equal 0, @investment.entries.where(source: "pluggy").sum(:amount), "the trade and its contribution still net to zero"
    assert_equal "CDB do mês", @investment.entries.find_by!(source: "pluggy", external_id: "mov-buy:in").notes
    assert_in_delta 1100, balance_on(@investment, TODAY), 0.01, "yesterday's reported value is now a known price"
    assert_in_delta 1111, balance_on(@investment, TODAY + 1), 0.01
    assert_in_delta 1000 * 1.1**(5.0 / 10), balance_on(@investment, APPLIED_ON + 5), 0.01, "earlier estimates stand"
    security = @investment.holdings.find_by!(date: TODAY + 1).security
    assert_not Security::Price.exists?(security: security, date: [ APPLIED_ON, TODAY, TODAY + 1 ]), "known days carry no estimate"
  end

  private

    def balance_on(account, date)
      account.balances.find_by(date: date, currency: "BRL")&.balance || 0
    end
end
