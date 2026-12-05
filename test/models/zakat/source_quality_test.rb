require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::SourceQualityTest < ActiveSupport::TestCase
  include ZakatTestData

  test "retains a dated closing figure as evidence but blocks its use during synchronization" do
    user = users(:empty)
    date = Date.current - 2
    account = create_zakat_cash(user, closing_on: date)
    sync_zakat_account(account)
    account.sync_later

    input = read_zakat(user, date)
    assert_equal :updating, input.sync_state.state
    assert_includes input.items.sole.issues, :sync_pending
    assert_nil Zakat::Engine.new.call(input).estimated_amount
  end

  test "an unverified source conversion cannot be rescued by reporting currency identity" do
    user = users(:empty)
    date = Date.current - 2
    account = create_zakat_cash(user, closing_on: date)
    sync_zakat_account(account)
    account.entries.create!(name: "Foreign transaction", date:, currency: "EUR", amount: 25, entryable: Transaction.new)

    input = read_zakat(user, date)
    assert_equal :identity, input.items.sole.fx.kind
    assert_includes input.items.sole.issues, :upstream_fx_gap
  end
end
