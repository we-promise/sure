require "test_helper"

class GocardlessAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = @family.gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key")
    @provider_account = @item.gocardless_accounts.create!(name: "Test account", currency: "GBP", gocardless_account_id: "test-account")
  end

  test "skips an unlinked account" do
    assert_nil GocardlessAccount::Processor.new(@provider_account).process
  end

  test "card debt reported negative by the bank syncs as a positive liability" do
    assert_synced_balance CreditCard, "-7863.92", "7863.92"
  end

  test "a card in credit syncs as a negative liability" do
    assert_synced_balance CreditCard, "50.00", "-50.00"
  end

  test "preserves a current account balance" do
    assert_synced_balance Depository, "3335.71", "3335.71"
  end

  test "a LOAN-coded account set up as Depository keeps the bank's sign" do
    @provider_account.update!(account_type: "LOAN")
    assert_synced_balance Depository, "-10000.00", "-10000.00"
  end

  test "a CACC-coded card set up as CreditCard is treated as debt" do
    @provider_account.update!(account_type: "CACC")
    assert_synced_balance CreditCard, "-250.00", "250.00"
  end

  test "keeps the existing balance when the provider reports none" do
    link_account Depository, "100.00"
    @provider_account.update!(current_balance: nil)
    GocardlessAccount::Processor.new(@provider_account).process
    assert_equal BigDecimal("100.00"), @account.reload.balance
  end

  test "imports a debit once across repeated syncs" do
    link_account Depository, "100.00"
    @provider_account.update!(raw_transactions_payload: [ {
      "transactionId" => "txn-1", "bookingDate" => Date.current.iso8601,
      "transactionAmount" => { "amount" => "-10.00", "currency" => "GBP" },
      "remittanceInformationUnstructured" => "Coffee", "pending" => false
    } ])
    processor = GocardlessAccount::Transactions::Processor.new(@provider_account)
    assert_equal 1, processor.process[:imported]
    assert_equal 1, processor.process[:imported]
    assert_equal 1, @account.entries.where(source: "gocardless").count
    assert_equal BigDecimal("10.00"), @account.entries.find_by!(source: "gocardless").amount
  end

  test "a booked update clears the pending state for a stable bank id" do
    link_account Depository, "100.00"
    transaction = {
      "transactionId" => "txn-1", "bookingDate" => Date.current.iso8601,
      "transactionAmount" => { "amount" => "-10.00", "currency" => "GBP" },
      "remittanceInformationUnstructured" => "Coffee", "pending" => true
    }
    @provider_account.update!(raw_transactions_payload: [ transaction ])
    processor = GocardlessAccount::Transactions::Processor.new(@provider_account)
    processor.process
    assert @account.entries.find_by!(source: "gocardless").entryable.pending?
    @provider_account.update!(raw_transactions_payload: [ transaction.merge("pending" => false) ])
    processor.process
    assert_not @account.entries.find_by!(source: "gocardless").entryable.pending?
    assert_equal 1, @account.entries.where(source: "gocardless").count
  end

  test "a hold that posts under a new id keeps the user's edits" do
    link_account Depository, "100.00"
    hold = {
      "bookingDate" => Date.current.iso8601, "transactionAmount" => { "amount" => "-10.00", "currency" => "GBP" },
      "remittanceInformationUnstructured" => "Coffee", "pending" => true
    }
    @provider_account.update!(raw_transactions_payload: [ hold ])
    GocardlessAccount::Processor.new(@provider_account).process
    entry = @account.entries.find_by!(source: "gocardless")
    entry.entryable.update!(category: categories(:food_and_drink))

    booked = hold.merge("transactionId" => "booked-1", "pending" => false)
    @provider_account.update!(raw_transactions_payload: [ booked ])
    GocardlessAccount::Processor.new(@provider_account).process

    entries = @account.entries.where(source: "gocardless")
    assert_equal 1, entries.count
    assert_equal entry.id, entries.first.id
    assert_equal categories(:food_and_drink), entries.first.entryable.category
    assert_not entries.first.entryable.pending?
  end

  test "a cancelled hold the user edited is kept and loses its pending flag" do
    link_account Depository, "100.00"
    hold = {
      "transactionId" => "hold-1", "bookingDate" => Date.current.iso8601,
      "transactionAmount" => { "amount" => "-10.00", "currency" => "GBP" },
      "remittanceInformationUnstructured" => "Hold", "pending" => true
    }
    @provider_account.update!(raw_transactions_payload: [ hold ])
    GocardlessAccount::Processor.new(@provider_account).process
    entry = @account.entries.find_by!(source: "gocardless")
    entry.mark_user_modified!

    @provider_account.update!(raw_transactions_payload: [])
    GocardlessAccount::Processor.new(@provider_account).process

    assert entry.reload.persisted?
    assert_not entry.entryable.reload.pending?
  end

  test "a cancelled pending hold is removed but booked entries stay" do
    link_account Depository, "100.00"
    # Different amounts, or the import adapter auto-claims the hold as the booked row.
    transaction = lambda do |id, pending|
      {
        "transactionId" => id, "bookingDate" => Date.current.iso8601,
        "transactionAmount" => { "amount" => pending ? "-10.00" : "-25.00", "currency" => "GBP" },
        "remittanceInformationUnstructured" => id, "pending" => pending
      }
    end
    @provider_account.update!(raw_transactions_payload: [ transaction.call("hold", true), transaction.call("posted", false) ])
    GocardlessAccount::Processor.new(@provider_account).process
    assert_equal 2, @account.entries.where(source: "gocardless").count

    @provider_account.update!(raw_transactions_payload: [ transaction.call("posted", false) ])
    GocardlessAccount::Processor.new(@provider_account).process

    assert_equal [ "posted" ], @account.entries.where(source: "gocardless").pluck(:external_id)
  end

  test "an unparseable balance never overwrites the account with zero" do
    link_account Depository, "100.00"
    @provider_account.upsert_from_gocardless!(
      id: "test-account", details: { currency: "GBP", name: "Test account" },
      balances: [ { balanceType: "interimAvailable", balanceAmount: { amount: "n/a", currency: "GBP" } } ]
    )
    assert_nil @provider_account.reload.current_balance

    GocardlessAccount::Processor.new(@provider_account).process

    assert_equal BigDecimal("100.00"), @account.reload.balance
  end

  private

    def link_account(type, bank_balance)
      @account = @family.accounts.create!(name: "Linked account", balance: bank_balance, currency: "GBP", accountable: type.new)
      @provider_account.update!(current_balance: bank_balance)
      @provider_account.ensure_account_provider!(@account)
      @provider_account.reload
    end

    def assert_synced_balance(type, bank_balance, expected)
      link_account type, bank_balance
      GocardlessAccount::Processor.new(@provider_account).process
      assert_equal BigDecimal(expected), @account.reload.balance
      assert_equal BigDecimal(expected), @account.cash_balance
    end
end
