# frozen_string_literal: true

require "test_helper"

class CoverflexAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    family = families(:empty)
    item = CoverflexItem.create!(
      family: family, name: "Meal wallet", email: "person@example.com",
      session_blob: { refresh_token: "refresh" }.to_json
    )
    @provider_account = item.coverflex_accounts.create!(
      account_id: "meal-pocket", name: "Meal wallet", currency: "EUR", current_balance: 123.45
    )
    @account = Account.create!(
      family: family, name: "Meal wallet", accountable: Depository.new(subtype: "checking"),
      balance: 0, currency: "EUR"
    )
    AccountProvider.create!(account: @account, provider: @provider_account)
  end

  test "records the provider balance as a current anchor without scheduling a duplicate sync" do
    @provider_account.stubs(:current_account).returns(@account)
    @account.expects(:sync_later).never

    CoverflexAccount::Processor.new(@provider_account).process

    anchor = @account.valuations.current_anchor.sole.entry
    assert_equal BigDecimal("123.45"), anchor.amount
    assert_equal Date.current, anchor.date
    assert_equal BigDecimal("123.45"), @account.reload.balance
  end

  test "updates a same-day anchor currency when linking a wallet with a different currency" do
    @account.update!(currency: "USD")
    @account.set_current_balance(80, schedule_sync: false)
    @provider_account.stubs(:current_account).returns(@account)

    CoverflexAccount::Processor.new(@provider_account).process

    anchor = @account.valuations.current_anchor.sole.entry
    assert_equal BigDecimal("123.45"), anchor.amount
    assert_equal "EUR", anchor.currency
  end

  test "preserves a future anchor's amount and currency when importing a historical balance" do
    @account.update!(currency: "USD")
    @account.set_current_balance(80, date: Date.current + 1.day, schedule_sync: false)
    anchor = @account.valuations.current_anchor.sole.entry
    @provider_account.stubs(:current_account).returns(@account)

    CoverflexAccount::Processor.new(@provider_account).process

    anchor.reload
    assert_equal Date.current + 1.day, anchor.date
    assert_equal BigDecimal("80"), anchor.amount
    assert_equal "USD", anchor.currency
    historical = @account.entries.valuations.find_by!(date: Date.current)
    assert_equal BigDecimal("123.45"), historical.amount
    assert_equal "EUR", historical.currency
  end

  test "reports a failure to create the balance anchor" do
    @provider_account.stubs(:current_account).returns(@account)
    @account.stubs(:set_current_balance).returns(Account::CurrentBalanceManager::Result.new(success?: false, error: "anchor failed"))

    error = assert_raises(CoverflexAccount::Processor::ProcessingError) do
      CoverflexAccount::Processor.new(@provider_account).process
    end
    assert_includes error.message, "anchor failed"
    assert_equal 0, @account.reload.balance
  end
end
