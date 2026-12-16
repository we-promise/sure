require "test_helper"

class PluggyAccount::Investments::DataHelpersTest < ActiveSupport::TestCase
  class Subject
    include PluggyAccount::Investments::DataHelpers
  end

  setup do
    @helpers = Subject.new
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
    assert security.offline?
    assert_nil security.exchange_operating_mic
    assert_equal "BR", security.country_code
    assert_equal "CDB - BANCO C6 S.A.", security.name
    assert_not listed.reload.offline?
    assert_equal security, @helpers.resolve_security("CDB0123", { "type" => "FIXED_INCOME" }), "found again on the next sync"
  end

  test "an unlisted investment never takes over a market-priced security with the same ticker and no exchange" do
    online = Security.create!(ticker: "LFT2029", name: "Someone's bond", offline: false)

    security = @helpers.resolve_security("lft2029", { "type" => "FIXED_INCOME", "name" => "Tesouro Selic 2029", "currencyCode" => "BRL" })

    assert_not_equal online, security
    assert_equal "PLUGGY:LFT2029", security.ticker
    assert security.offline?
    online.reload
    assert_equal "Someone's bond", online.name
    assert_not online.offline?
    assert_equal security, @helpers.resolve_security("LFT2029", { "type" => "FIXED_INCOME" }), "found again on the next sync"
  end

  test "losing a race to create the security leaves the import's transaction usable" do
    winner = Security.create!(ticker: "CDB0456", name: "CDB", offline: true)
    loser = Security.new(ticker: "CDB0456")
    loser.stubs(:valid?).returns(true) # the create reaches the unique index, as in a real race
    Security.stubs(:find_or_initialize_by_ticker_and_exchange).returns(loser)

    security = Security.transaction do
      found = @helpers.resolve_security("CDB0456", { "type" => "FIXED_INCOME", "name" => "CDB" })
      Security.count # raises PG::InFailedSqlTransaction if the unique violation aborted the outer transaction
      found
    end

    assert_equal winner, security
  end

  test "fixed income is keyed by Pluggy's investment id even when it has a code, anything else by its code or ISIN" do
    assert_equal "INV-1", @helpers.security_key("id" => "inv-1", "code" => "CDB123", "isin" => "BRCDB123", "type" => "FIXED_INCOME")
    assert_equal "INV-2", @helpers.security_key(id: "inv-2", code: "LTN2029", type: "fixed_income")
    assert_equal "PETR4", @helpers.security_key("id" => "inv-3", "code" => "petr4 ", "type" => "EQUITY")
    assert_equal "BRFUND000", @helpers.security_key("id" => "inv-4", "code" => "", "isin" => "BRFUND000", "type" => "MUTUAL_FUND")
    assert_equal "INV-5", @helpers.security_key("id" => "inv-5", "type" => "MUTUAL_FUND")
    assert_equal "", @helpers.security_key("type" => "FIXED_INCOME")
  end
end
