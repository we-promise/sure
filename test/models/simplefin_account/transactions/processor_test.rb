require "test_helper"

class SimplefinAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)

    @simplefin_item = SimplefinItem.create!(
      family: @family,
      name: "Test SimpleFIN",
      access_url: "https://example.com/access"
    )

    @account = Account.create!(
      family: @family,
      name: "Checking",
      currency: "USD",
      balance: 1000,
      accountable: Depository.new(subtype: "checking")
    )

    # Epoch timestamps: one old (90 days ago), one recent (10 days ago), one on the boundary
    @old_posted      = 90.days.ago.to_i
    @recent_posted   = 10.days.ago.to_i
    @boundary_posted = 30.days.ago.to_i

    @simplefin_account = SimplefinAccount.create!(
      simplefin_item: @simplefin_item,
      name: "Checking",
      account_id: "ACT-checking-001",
      currency: "USD",
      account_type: "checking",
      current_balance: 1000,
      raw_transactions_payload: [
        { "id" => "TRN-old",      "posted" => @old_posted,      "amount" => "-20.00", "description" => "Old charge",      "payee" => "Old Payee" },
        { "id" => "TRN-boundary", "posted" => @boundary_posted, "amount" => "-30.00", "description" => "Boundary charge", "payee" => "Boundary Payee" },
        { "id" => "TRN-recent",   "posted" => @recent_posted,   "amount" => "-40.00", "description" => "Recent charge",   "payee" => "Recent Payee" }
      ]
    )

    @account.update!(simplefin_account_id: @simplefin_account.id)
  end

  # --- sync_start_date filter ---

  test "all transactions are created when sync_start_date is nil" do
    assert_nil @simplefin_item.sync_start_date

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    assert_equal 3, @account.entries.count
  end

  test "transactions before sync_start_date are excluded" do
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    # old (90d ago) is excluded; boundary (30d ago) and recent (10d ago) pass
    assert_equal 2, @account.entries.count
    external_ids = @account.entries.pluck(:external_id)
    assert_includes external_ids, "simplefin_TRN-boundary"
    assert_includes external_ids, "simplefin_TRN-recent"
    assert_not_includes external_ids, "simplefin_TRN-old"
  end

  test "transaction posted exactly on sync_start_date is included" do
    @simplefin_item.update!(sync_start_date: Time.at(@boundary_posted).utc.to_date)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    external_ids = @account.entries.pluck(:external_id)
    assert_includes external_ids, "simplefin_TRN-boundary",
      "transaction posted exactly on sync_start_date must be included"
  end

  test "all transactions are excluded when sync_start_date is in the future" do
    @simplefin_item.update!(sync_start_date: 1.day.from_now.to_date)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    assert_equal 0, @account.entries.count
  end

  test "pending transaction with posted 0 and recent transacted_at is included" do
    @simplefin_account.update!(raw_transactions_payload: [
      { "id" => "TRN-pending", "posted" => 0, "transacted_at" => @recent_posted,
        "amount" => "-5.00", "description" => "Pending charge", "payee" => "Shop" }
    ])
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)
    Rails.configuration.x.simplefin.stubs(:include_pending).returns(true)
    Setting.stubs(:syncs_include_pending).returns(true)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    assert_equal 1, @account.entries.count,
      "pending row with posted:0 and recent transacted_at must not be filtered out"
  end

  test "pending transaction with posted 0 and old transacted_at is excluded" do
    @simplefin_account.update!(raw_transactions_payload: [
      { "id" => "TRN-pending-old", "posted" => 0, "transacted_at" => @old_posted,
        "amount" => "-5.00", "description" => "Old pending", "payee" => "Shop" }
    ])
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)
    Rails.configuration.x.simplefin.stubs(:include_pending).returns(true)
    Setting.stubs(:syncs_include_pending).returns(true)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    assert_equal 0, @account.entries.count,
      "pending row with old transacted_at must be filtered out"
  end

  test "ISO date string for posted is parsed correctly" do
    iso_date = 10.days.ago.to_date.iso8601   # e.g. "2026-12-03"
    @simplefin_account.update!(raw_transactions_payload: [
      { "id" => "TRN-iso", "posted" => iso_date,
        "amount" => "-8.00", "description" => "ISO date charge", "payee" => "Store" }
    ])
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    assert_equal 1, @account.entries.count,
      "ISO date string for posted must be parsed correctly, not truncated to epoch 2026"
  end

  test "boolean posted value does not raise and valid transactions in the same payload are processed" do
    # Providers can store posted: true (a JSON boolean) which cannot be parsed as a
    # timestamp. The filter must not raise — it should pass the malformed row through
    # and still process every other row in the payload.
    @simplefin_account.update!(raw_transactions_payload: [
      { "id" => "TRN-bool",   "posted" => true,          "amount" => "-1.00", "description" => "Bool posted",   "payee" => "X" },
      { "id" => "TRN-recent", "posted" => @recent_posted, "amount" => "-40.00", "description" => "Recent charge", "payee" => "Shop" }
    ])
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    assert_nothing_raised do
      SimplefinAccount::Transactions::Processor.new(@simplefin_account).process
    end

    # TRN-recent must be created; TRN-bool passes through (no parseable date)
    external_ids = @account.entries.pluck(:external_id)
    assert_includes external_ids, "simplefin_TRN-recent",
      "valid transaction alongside a boolean-posted row must still be processed"
  end

  test "transaction with no parseable date is rejected when sync_start_date is set" do
    @simplefin_account.update!(raw_transactions_payload: [
      { "id" => "TRN-no-date", "posted" => 0, "transacted_at" => nil,
        "amount" => "-9.00", "description" => "No date", "payee" => "Unknown" }
    ])
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    assert_equal 0, @account.entries.count,
      "row with no parseable date must be rejected when sync_start_date is set"
  end

  test "credit card account uses transacted_at over posted for the cutoff" do
    # For credit/loan accounts the entry processor date = transacted_at || posted.
    # A row whose posted is old but transacted_at is recent should be INCLUDED.
    credit_account = Account.create!(
      family: @family,
      name: "Visa",
      currency: "USD",
      balance: 500,
      accountable: CreditCard.new
    )
    credit_sfa = SimplefinAccount.create!(
      simplefin_item: @simplefin_item,
      name: "Visa",
      account_id: "ACT-visa-001",
      currency: "USD",
      account_type: "credit_card",
      current_balance: 500,
      raw_transactions_payload: [
        { "id" => "TRN-cc-recent", "posted" => @old_posted, "transacted_at" => @recent_posted,
          "amount" => "-15.00", "description" => "Credit charge", "payee" => "Shop" }
      ]
    )
    credit_account.update!(simplefin_account_id: credit_sfa.id)
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    SimplefinAccount::Transactions::Processor.new(credit_sfa).process

    assert_equal 1, credit_account.entries.count,
      "credit card row with old posted but recent transacted_at must be included"
  end

  # --- idempotency ---

  test "reprocessing the same payload does not create duplicate entries" do
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    2.times { SimplefinAccount::Transactions::Processor.new(@simplefin_account).process }

    assert_equal 2, @account.entries.count, "entries must not be duplicated on second run"
  end
end
