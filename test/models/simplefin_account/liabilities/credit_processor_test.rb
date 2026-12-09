require "test_helper"

class SimplefinAccount::Liabilities::CreditProcessorTest < ActiveSupport::TestCase
  test "stores zero remaining credit instead of retaining stale positive credit" do
    account = accounts(:credit_card)
    account.accountable.update!(available_credit: 5_000)
    simplefin_account = SimplefinAccount.new(available_balance: 0)
    simplefin_account.stubs(:current_account).returns(account)

    SimplefinAccount::Liabilities::CreditProcessor.new(simplefin_account).process

    assert_equal 0, account.accountable.reload.available_credit
  end
end
