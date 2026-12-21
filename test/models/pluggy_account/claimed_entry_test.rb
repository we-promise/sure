# frozen_string_literal: true

require "test_helper"

# A row can book an entry the user typed by hand, which the import then
# takes over instead of adding a second one. The account is saved afterwards
# for its balance, and must not trip over the entry the import set aside.
class PluggyAccount::ClaimedEntryTest < ActiveSupport::TestCase
  test "a row that claims an entry typed by hand still leaves the account's balance updated" do
    pluggy_account = pluggy_accounts(:one)
    account = accounts(:depository)
    AccountProvider.create!(account: account, provider: pluggy_account)
    manual = account.entries.create!(name: "Padaria", date: Date.new(2026, 12, 10), amount: 80, currency: account.currency, entryable: Transaction.new)
    pluggy_account.update!(currency: account.currency, current_balance: 432.1, raw_transactions_payload: [
      { "id" => "post-A", "amount" => -80, "status" => "POSTED", "date" => "2026-12-10T12:00:00.000Z", "description" => "PADARIA SA" }
    ])

    result = PluggyAccount::Processor.new(pluggy_account.reload).process

    assert_nil result[:error]
    assert_equal "post-A", manual.reload.external_id
    assert_equal BigDecimal("432.1"), Account.find(account.id).balance
    assert_equal 1, account.entries.where(amount: 80, date: Date.new(2026, 12, 10)).count
  end
end
