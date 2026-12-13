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
    @simplefin_item.update!(sync_start_date: Time.at(@boundary_posted).to_date)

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

  test "sync_start_date filter ignores transactions with missing or zero posted timestamp" do
    @simplefin_account.update!(raw_transactions_payload: [
      { "id" => "TRN-no-posted",   "posted" => 0,   "amount" => "-5.00", "description" => "No posted",   "payee" => "X" },
      { "id" => "TRN-nil-posted",  "posted" => nil, "amount" => "-6.00", "description" => "Nil posted",  "payee" => "Y" },
      { "id" => "TRN-good",        "posted" => @recent_posted, "amount" => "-7.00", "description" => "Good", "payee" => "Z" }
    ])
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    SimplefinAccount::Transactions::Processor.new(@simplefin_account).process

    # zero/nil posted fail the `posted > 0` guard and are excluded; the good one passes
    assert_equal 1, @account.entries.count
    assert_equal "simplefin_TRN-good", @account.entries.first.external_id
  end

  # --- idempotency ---

  test "reprocessing the same payload does not create duplicate entries" do
    @simplefin_item.update!(sync_start_date: 31.days.ago.to_date)

    2.times { SimplefinAccount::Transactions::Processor.new(@simplefin_account).process }

    assert_equal 2, @account.entries.count, "entries must not be duplicated on second run"
  end
end
