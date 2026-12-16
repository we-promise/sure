require "test_helper"

class PluggyAccount::Investments::DataHelpersTest < ActiveSupport::TestCase
  class Subject
    include PluggyAccount::Investments::DataHelpers

    def initialize(pluggy_account)
      @pluggy_account = pluggy_account
    end
  end

  setup do
    @pluggy_account = pluggy_accounts(:one)
    @helpers = Subject.new(@pluggy_account)
    @scope = @pluggy_account.pluggy_item_id.delete("-").first(12).upcase
  end

  test "a listed investment resolves on B3 like any provider's ticker" do
    resolver = mock("resolver")
    resolver.expects(:resolve).returns(securities(:aapl))
    Security::Resolver.expects(:new).with("PETR4", exchange_operating_mic: "BVMF", country_code: "BR").returns(resolver)

    assert_equal securities(:aapl), @helpers.resolve_security("petr4", { "type" => "EQUITY", "currencyCode" => "BRL" })
  end

  test "an unlisted investment gets its own offline security, never a listed one with the same ticker" do
    listed = Security.create!(ticker: "CDB0123", name: "Listed", exchange_operating_mic: "BVMF")
    Security::Resolver.expects(:new).never

    security = @helpers.resolve_security("cdb0123", { "type" => "FIXED_INCOME", "name" => "CDB  -  BANCO C6 S.A.", "currencyCode" => "BRL" })

    assert_not_equal listed, security
    assert_equal "PLUGGY:CDB0123", security.ticker
    assert security.offline?
    assert_nil security.exchange_operating_mic
    assert_equal "BR", security.country_code
    assert_equal "CDB - BANCO C6 S.A.", security.name
    assert_not listed.reload.offline?
    assert_equal security, @helpers.resolve_security("CDB0123", { "type" => "FIXED_INCOME" }), "found again on the next sync"
  end

  test "an unlisted investment never takes over a security with the same ticker and no exchange, whether it has market prices or not" do
    online = Security.create!(ticker: "FUNDX11", name: "Someone's ETF", offline: false)
    custom = Security.create!(ticker: "12345678000199", name: "A family's own security", offline: true)
    fund = { "type" => "MUTUAL_FUND", "name" => "Fundo XYZ FIC", "currencyCode" => "BRL" }

    security = @helpers.resolve_security("fundx11", fund)
    assert_equal "PLUGGY:FUNDX11", security.ticker
    assert security.offline?

    # A market security goes offline when its price fetches keep failing.
    online.update!(offline: true)
    assert_equal security, @helpers.resolve_security("FUNDX11", fund), "the position stays on its own security"
    assert_equal "Someone's ETF", online.reload.name

    assert_equal "PLUGGY:12345678000199", @helpers.resolve_security("12345678000199", fund).ticker
    assert_equal "A family's own security", custom.reload.name
  end

  test "losing a race to create the security leaves the import's transaction usable" do
    winner = Security.create!(ticker: "PLUGGY:CDB0456", name: "CDB", offline: true)
    loser = Security.new(ticker: "PLUGGY:CDB0456")
    loser.stubs(:valid?).returns(true) # the create reaches the unique index, as in a real race
    Security.stubs(:find_or_initialize_by_ticker_and_exchange).returns(loser)

    security = Security.transaction do
      found = @helpers.resolve_security("CDB0456", { "type" => "FIXED_INCOME", "name" => "CDB" })
      Security.count # raises PG::InFailedSqlTransaction if the unique violation aborted the outer transaction
      found
    end

    assert_equal winner, security
  end

  test "fixed income is keyed by Pluggy's investment id and its connection even when it has a code, anything else by its code or ISIN" do
    assert_equal "INV-1:#{@scope}", @helpers.security_key("id" => "inv-1", "code" => "CDB123", "isin" => "BRCDB123", "type" => "FIXED_INCOME")
    assert_equal "INV-2:#{@scope}", @helpers.security_key(id: "inv-2", code: "LTN2029", type: "fixed_income")
    assert_equal "PETR4", @helpers.security_key("id" => "inv-3", "code" => "petr4 ", "type" => "EQUITY")
    assert_equal "BRFUND000", @helpers.security_key("id" => "inv-4", "code" => "", "isin" => "BRFUND000", "type" => "MUTUAL_FUND")
    assert_equal "INV-5", @helpers.security_key("id" => "inv-5", "type" => "MUTUAL_FUND")
    assert_equal "", @helpers.security_key("type" => "FIXED_INCOME")
  end

  test "another family that connects the same Pluggy item gets fixed-income securities of its own" do
    other_item = PluggyItem.create!(family: families(:empty), name: "Same item", client_id: "c", client_secret: "s", pluggy_item_id: pluggy_items(:one).pluggy_item_id)
    other_account = other_item.pluggy_accounts.create!(account_id: @pluggy_account.account_id, name: "Investimentos", account_type: "investment", currency: "BRL")
    bond = { "id" => "inv-1", "code" => "CDB123", "name" => "CDB Banco", "type" => "FIXED_INCOME", "currencyCode" => "BRL" }

    ours = @helpers.resolve_security(@helpers.security_key(bond), bond)
    theirs_helpers = Subject.new(other_account)
    theirs = theirs_helpers.resolve_security(theirs_helpers.security_key(bond), bond)

    assert_not_equal ours, theirs
    assert_equal "PLUGGY:INV-1:#{@scope}", ours.ticker
  end
end
