require "test_helper"

class Transaction::ActivitySecurityPreloaderTest < ActiveSupport::TestCase
  test "preloads activity securities for transactions" do
    transaction = Transaction.new(extra: { "security_id" => securities(:aapl).id })

    Transaction::ActivitySecurityPreloader.new([ transaction ]).preload

    assert_equal securities(:aapl), transaction.activity_security
  end

  test "preloads activity securities for entry collections" do
    transaction = Transaction.new(extra: { "security_id" => securities(:aapl).id })
    entry = Entry.new(account: accounts(:depository), entryable: transaction, date: Date.current, name: "Dividend", amount: 10, currency: "USD")

    Transaction::ActivitySecurityPreloader.new([ entry ]).preload

    assert_equal securities(:aapl), transaction.activity_security
  end

  test "preloads provider associations for fund-scheme accounts only" do
    fund_account = accounts(:investment)
    fund_security = Security.create!(ticker: "0P0000YWL1", name: "Fund Scheme")
    fund_transaction = Transaction.new(extra: { "security_id" => fund_security.id })
    fund_entry = Entry.new(account: fund_account, entryable: fund_transaction, date: Date.current, name: "Dividend", amount: 10, currency: "USD")
    other_account = accounts(:depository)
    other_transaction = Transaction.new
    other_entry = Entry.new(account: other_account, entryable: other_transaction, date: Date.current, name: "Coffee", amount: 5, currency: "USD")

    Transaction::ActivitySecurityPreloader.new([ fund_entry, other_entry ]).preload

    assert_equal fund_security, fund_transaction.activity_security
    assert_nil other_transaction.activity_security
    assert fund_entry.association(:account).loaded?
    assert fund_entry.account.association(:account_providers).loaded?
  end

  test "does not load provider records when no row uses a fund scheme" do
    account = accounts(:investment)
    transaction = Transaction.new(extra: { "security_id" => securities(:aapl).id })
    entry = Entry.new(account: account, entryable: transaction, date: Date.current, name: "Dividend", amount: 10, currency: "USD")

    queries = capture_sql_queries { Transaction::ActivitySecurityPreloader.new([ entry ]).preload }

    assert_empty queries.grep(/FROM "account_providers"/)
    assert_empty queries.grep(/FROM "plaid_accounts"/)
    assert_empty queries.grep(/FROM "simplefin_accounts"/)
    assert_empty queries.grep(/FROM "lunchflow_accounts"/)
    assert_empty queries.grep(/FROM "enable_banking_accounts"/)
  end

  test "sets nil when the referenced security cannot be found" do
    transaction = Transaction.new(extra: { "security_id" => SecureRandom.uuid })

    Transaction::ActivitySecurityPreloader.new([ transaction ]).preload

    assert_nil transaction.activity_security
  end
end
