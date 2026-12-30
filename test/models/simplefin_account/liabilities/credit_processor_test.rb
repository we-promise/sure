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

  test "keeps a manually locked available credit" do
    account = accounts(:credit_card)
    card = account.accountable
    card.update!(available_credit: 5_000)
    card.lock_attr!(:available_credit)
    simplefin_account = SimplefinAccount.new(available_balance: 0)
    simplefin_account.stubs(:current_account).returns(account)

    SimplefinAccount::Liabilities::CreditProcessor.new(simplefin_account).process

    assert_equal 5_000, card.reload.available_credit
  end

  test "keeps an available credit locked after the card was loaded" do
    account = accounts(:credit_card)
    # Cache the accountable on the account chain, then edit it through a fresh
    # instance as a concurrent manual edit would.
    account.accountable.update!(available_credit: 5_000)
    concurrent = CreditCard.find(account.accountable_id)
    concurrent.update!(available_credit: 1_234)
    concurrent.lock_attr!(:available_credit)
    simplefin_account = SimplefinAccount.new(available_balance: 0)
    simplefin_account.stubs(:current_account).returns(account)

    SimplefinAccount::Liabilities::CreditProcessor.new(simplefin_account).process

    assert_equal 1_234, account.accountable.reload.available_credit
  end

  test "does not overwrite available credit when provider amount is malformed" do
    account = accounts(:credit_card)
    account.accountable.update!(available_credit: 5_000)
    simplefin_account = SimplefinAccount.new(available_balance: "not-a-number")
    simplefin_account.stubs(:current_account).returns(account)

    SimplefinAccount::Liabilities::CreditProcessor.new(simplefin_account).process

    assert_equal 5_000, account.accountable.reload.available_credit
  end
end
