require "test_helper"

class AkahuItem::ImporterTest < ActiveSupport::TestCase
  class FakeAkahuProvider
    attr_reader :transaction_calls

    def initialize(posted_transactions: nil, pending_transactions: nil, pending_error: nil)
      @transaction_calls = []
      @posted_transactions = posted_transactions
      @pending_transactions = pending_transactions
      @pending_error = pending_error
    end

    def get_accounts
      [
        {
          _id: "acc_123",
          name: "Everyday",
          type: "CHECKING",
          status: "ACTIVE",
          connection: { _id: "conn_1", name: "Test Bank", logo: "https://example.com/logo.png" },
          balance: { currency: "NZD", current: 123.45, available: 100.00 },
          formatted_account: "12-3456-0000000-00",
          meta: { holder: "Test Person" }
        }
      ]
    end

    def get_pending_transactions
      raise Provider::Akahu::AkahuError.new(@pending_error, :server_error) if @pending_error

      @pending_transactions || [
        {
          _id: "pending_1",
          _account: "acc_123",
          date: "2026-01-20",
          description: "Pending transaction",
          amount: -10.00
        }
      ]
    end

    def get_account_transactions(account_id:, start_date: nil, end_date: nil)
      @transaction_calls << { account_id: account_id, start_date: start_date, end_date: end_date }
      @posted_transactions || [
        {
          _id: "tx_1",
          _account: account_id,
          date: "2026-01-19",
          description: "Posted transaction",
          amount: -20.00
        }
      ]
    end
  end

  setup do
    @family = families(:empty)
    @akahu_item = AkahuItem.create!(
      family: @family,
      name: "Test Akahu",
      app_token: "akahu-app-credential",
      user_token: "akahu-user-credential"
    )
    @akahu_account = AkahuAccount.create!(
      akahu_item: @akahu_item,
      name: "Old name",
      account_id: "acc_123",
      currency: "NZD"
    )
    @account = Account.create!(
      family: @family,
      name: "Everyday",
      accountable: Depository.new(subtype: "checking"),
      balance: 0,
      currency: "NZD"
    )
    AccountProvider.create!(account: @account, provider: @akahu_account)
  end

  test "imports account snapshots and stores posted plus pending transactions" do
    provider = FakeAkahuProvider.new

    result = AkahuItem::Importer.new(@akahu_item, akahu_provider: provider).import

    assert result[:success]
    assert_equal 1, result[:accounts_updated]
    assert_equal 2, result[:transactions_imported]

    @akahu_account.reload
    assert_equal "Test Bank - Everyday", @akahu_account.name
    assert_equal BigDecimal("123.45"), @akahu_account.current_balance
    assert_equal "12-3456-0000000-00", @akahu_account.formatted_account
    assert_equal "Test Bank", @akahu_account.institution_metadata["name"]
    assert_not @akahu_account.institution_metadata.key?("account_number"),
      "the account number belongs in the encrypted formatted_account only"
    assert_not @akahu_account.institution_metadata.key?("holder"),
      "the holder's name must not be copied into plaintext metadata"

    transactions = @akahu_account.raw_transactions_payload
    assert_equal [ "tx_1", "pending_1" ], transactions.map { |tx| tx["_id"] }
    assert_equal true, transactions.second["_pending"]
    assert_equal "acc_123", provider.transaction_calls.first[:account_id]
  end

  test "keeps updating per-fund accounts as a portfolio is sold down to one fund" do
    portfolio = {
      "_id" => "acc_kernel",
      "name" => "Portfolio",
      "type" => "INVESTMENT",
      "balance" => { "current" => 150, "currency" => "NZD" },
      "meta" => { "portfolio" => [
        { "name" => "Global 100", "value" => 100, "fund_id" => "143705" },
        { "name" => "High Growth", "value" => 50, "fund_id" => "157210" }
      ] }
    }
    importer = AkahuItem::Importer.new(@akahu_item, akahu_provider: FakeAkahuProvider.new)
    importer.send(:import_accounts, { items: [ portfolio ] })
    funds = @akahu_item.akahu_accounts.where(account_id: [ "acc_kernel::143705", "acc_kernel::157210" ]).index_by(&:account_id)
    funds.each_value.with_index do |fund, index|
      AccountProvider.create!(account: @family.accounts.create!(name: "Fund #{index}", balance: 0, currency: "NZD", accountable: Investment.new), provider: fund)
    end

    portfolio["meta"]["portfolio"] = [ { "name" => "Global 100", "value" => 120, "fund_id" => "143705" } ]
    importer.send(:import_accounts, { items: [ portfolio ] })

    assert_equal BigDecimal("120"), funds["acc_kernel::143705"].reload.current_balance
    assert_equal BigDecimal("0"), funds["acc_kernel::157210"].reload.current_balance
  end

  test "initial sync fetches full history instead of clamping to a recent window" do
    provider = FakeAkahuProvider.new

    AkahuItem::Importer.new(@akahu_item, akahu_provider: provider).import

    start_date = provider.transaction_calls.first[:start_date]
    assert_nil start_date,
      "initial sync should omit the start date so Akahu returns the full accessible history"
  end

  test "removes pending transactions that disappear from latest pending response" do
    pending = [ pending_transaction(description: "Pending card auth", amount: -8.00) ]
    import_with(pending_transactions: pending, posted_transactions: [])
    process_transactions

    assert_equal 1, pending_entries.count

    import_with(pending_transactions: [], posted_transactions: [])
    process_transactions

    @akahu_account.reload
    assert_empty pending_entries
    assert_empty @akahu_account.raw_transactions_payload.select { |tx| tx["_pending"] }
  end

  # Pruning decides "pending" as Transaction#pending? does. A ::boolean cast
  # raised on "maybe", failing the step on every sync, and read "no" as posted.
  [ "maybe", "no" ].each do |flag|
    test "prunes a disappeared pending transaction whose stored flag is #{flag.inspect}" do
      import_with(pending_transactions: [ pending_transaction(description: "Pending card auth", amount: -8.00) ], posted_transactions: [])
      process_transactions
      entry = pending_entries.sole
      reflag(entry, flag)
      assert entry.reload.entryable.pending?

      import_with(pending_transactions: [], posted_transactions: [])
      result = process_transactions

      assert_equal 1, result[:pruned_pending]
      assert_not Entry.exists?(entry.id), "a #{flag.inspect}-flagged pending entry missing from the fetch should be pruned"
    end
  end

  test "keeps a disappeared transaction whose stored flag is the string \"false\"" do
    import_with(pending_transactions: [ pending_transaction(description: "Pending card auth", amount: -8.00) ], posted_transactions: [])
    process_transactions
    entry = pending_entries.sole
    reflag(entry, "false")

    import_with(pending_transactions: [], posted_transactions: [])
    result = process_transactions

    assert_equal 0, result[:pruned_pending]
    assert Entry.exists?(entry.id)
  end

  test "keeps unchanged pending transactions without creating duplicates" do
    pending = [ pending_transaction(description: "Pending card auth", amount: -8.00) ]
    import_with(pending_transactions: pending, posted_transactions: [])
    process_transactions

    original_entry = pending_entries.first

    import_with(pending_transactions: pending, posted_transactions: [])
    process_transactions

    assert_equal 1, pending_entries.count
    assert_equal original_entry.id, pending_entries.first.id
  end

  test "replaces changed pending transactions" do
    import_with(pending_transactions: [ pending_transaction(description: "Pending card auth", amount: -8.00) ], posted_transactions: [])
    process_transactions

    original_entry = pending_entries.first

    import_with(pending_transactions: [ pending_transaction(description: "Pending card auth", amount: -10.00) ], posted_transactions: [])
    process_transactions

    assert_equal 1, pending_entries.count
    replacement_entry = pending_entries.first
    assert_not_equal original_entry.id, replacement_entry.id
    assert_equal BigDecimal("10.0"), replacement_entry.amount
  end

  test "preserves existing pending transactions when pending fetch fails" do
    pending = [ pending_transaction(description: "Pending card auth", amount: -8.00) ]
    import_with(pending_transactions: pending, posted_transactions: [])
    process_transactions

    original_entry = pending_entries.first

    import_with(posted_transactions: [], pending_error: "Akahu pending unavailable")
    process_transactions

    assert_equal 1, pending_entries.count
    assert_equal original_entry.id, pending_entries.first.id
    assert_equal 1, @akahu_account.reload.raw_transactions_payload.count { |tx| tx["_pending"] }
  end

  test "posted transaction can claim matching pending before stale pending pruning" do
    pending = [ pending_transaction(description: "Pending card auth", amount: -8.00, date: "2026-01-15") ]
    import_with(pending_transactions: pending, posted_transactions: [])
    process_transactions

    original_entry = pending_entries.first
    import_with(
      pending_transactions: [],
      posted_transactions: [
        {
          _id: "posted_1",
          _account: "acc_123",
          date: "2026-01-16",
          description: "Posted card auth",
          amount: -8.00
        }
      ]
    )
    process_transactions

    original_entry.reload
    assert_empty pending_entries
    assert_equal "akahu_posted_1", original_entry.external_id
    assert_equal false, original_entry.entryable.pending?
  end

  private

    def import_with(posted_transactions: [], pending_transactions: [], pending_error: nil)
      provider = FakeAkahuProvider.new(
        posted_transactions: posted_transactions,
        pending_transactions: pending_transactions,
        pending_error: pending_error
      )
      AkahuItem::Importer.new(@akahu_item, akahu_provider: provider).import
    end

    def process_transactions
      AkahuAccount::Transactions::Processor.new(@akahu_account.reload).process
    end

    def pending_entries
      @account.entries
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
        .where(source: "akahu")
        .where(Transaction.pending_sql("transactions", providers: %w[akahu]))
    end

    def reflag(entry, flag)
      transaction = entry.entryable
      transaction.update!(extra: transaction.extra.merge("akahu" => transaction.extra["akahu"].merge("pending" => flag)))
    end

    def pending_transaction(description:, amount:, date: "2026-01-15")
      {
        _account: "acc_123",
        date: date,
        description: description,
        amount: amount,
        type: "DEBIT"
      }
    end
end
