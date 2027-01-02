require "test_helper"

class TradeRepublicAccountProcessorTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test "sets the current balance anchor without scheduling an account sync" do
    provider_account = trade_republic_accounts(:cash_account)
    account = provider_account.trade_republic_item.family.accounts.create!(
      name: "TR Cash", balance: 0, currency: "EUR", accountable: Depository.new
    )
    provider_account.ensure_account_provider!(account)

    assert_no_difference -> { account.syncs.count } do
      assert_no_enqueued_jobs only: SyncJob do
        TradeRepublicAccount::Processor.new(provider_account.reload).process
      end
    end

    assert account.reload.has_current_anchor?
    assert_equal BigDecimal("500"), account.current_anchor_balance.to_d
  end

  test "keeps the balance of an account linked before its first reading" do
    provider_account = trade_republic_accounts(:cash_account)
    provider_account.update!(current_balance: nil, cash_balance: nil)
    account = provider_account.trade_republic_item.family.accounts.create!(
      name: "Manual", balance: 1234, cash_balance: 1234, currency: "EUR", accountable: Depository.new
    )
    provider_account.ensure_account_provider!(account)

    TradeRepublicAccount::Processor.new(provider_account.reload).process

    assert_equal BigDecimal("1234"), account.reload.balance.to_d
    assert_not account.has_current_anchor?
    summary = provider_account.trade_republic_item.reconciliation_summary
    assert_not_includes summary.map { |row| row[:account_id] }, account.id
  end
end
