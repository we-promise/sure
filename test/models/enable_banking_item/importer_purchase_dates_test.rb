require "test_helper"

# Cards whose booked purchases have no booking_date, only the purchase date and a
# value_date shared by the whole month.
class EnableBankingItem::ImporterPurchaseDatesTest < ActiveSupport::TestCase
  setup do
    travel_to Date.new(2026, 10, 20)
    @account = accounts(:credit_card)
    @account.update!(currency: "EUR")
    @item = EnableBankingItem.create!(
      family: @account.family,
      name: "Test bank",
      country_code: "IT",
      application_id: "test_app_id",
      client_certificate: "test_cert",
      session_id: "test_session",
      session_expires_at: 1.day.from_now,
      sync_start_date: Date.new(2026, 9, 1)
    )
    @card = EnableBankingAccount.create!(
      enable_banking_item: @item,
      name: "Card",
      uid: "test-purchase-dates",
      account_id: "5b0f3c1e-7d0c-4f55-9a53-0c1de2a4b6f7",
      currency: "EUR",
      account_type: "CARD"
    )
    AccountProvider.create!(account: @account, provider: @card)
    @purchases = [
      purchase("12.5", "2026-10-06"),
      purchase("48.07", "2026-10-09", remittance: "EXAMPLE SHOP"),
      purchase("12.5", "2026-10-14")
    ]
  end

  test "imports each purchase on its purchase date, equal ones included" do
    2.times do
      sync(@purchases)

      assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-09", 48.07 ], [ "2026-10-14", 12.5 ] ], imported
    end
  end

  test "moves entries imported under the shared date without importing them twice" do
    store_as_before(@purchases.first(2))
    assert_equal [ [ "2026-10-01", 12.5 ], [ "2026-10-01", 48.07 ] ], imported
    ids = entries.pluck(:id)

    sync(@purchases)

    assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-09", 48.07 ], [ "2026-10-14", 12.5 ] ], imported
    assert_empty ids - entries.pluck(:id)
  end

  test "moves stored entries even when the response no longer has them" do
    store_as_before(@purchases.first(2))

    sync([])

    assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-09", 48.07 ] ], imported
  end

  test "keeps an entry the user edited, without a second copy" do
    store_as_before([ @purchases.first ])
    entry = entries.sole
    entry.update!(notes: "Team breakfast")
    entry.mark_user_modified!

    sync([ @purchases.first ])

    assert_equal entry, entries.sole
    assert_equal "Team breakfast", entry.reload.notes
    assert_equal Date.new(2026, 10, 1), entry.date
  end

  test "keeps purchases made after a start date that falls after their value_date" do
    @item.update!(sync_start_date: Date.new(2026, 10, 8))

    sync(@purchases)

    assert_equal [ [ "2026-10-09", 48.07 ], [ "2026-10-14", 12.5 ] ], imported
  end

  test "keeps a purchase delivered weeks later, around its value_date" do
    travel_to Date.new(2026, 10, 31)
    @item.stubs(:last_synced_at).returns(1.day.ago)
    @card.update!(raw_transactions_payload: [ purchase("9.0", "2026-09-28", value_date: "2026-10-31") ])

    sync([ purchase("20.0", "2026-10-02", value_date: "2026-10-31") ])

    assert_includes imported, [ "2026-10-02", 20.0 ]
  end

  test "keeps asking for rows from before the shared value_date" do
    @item.stubs(:last_synced_at).returns(1.hour.ago)
    sync(@purchases)

    assert_equal Date.new(2026, 9, 24), importer.send(:determine_sync_start_date, @card.reload)
  end

  test "a pending purchase settles into its booked row" do
    pending = purchase("12.5", "2026-10-06", status: "PDNG")
    sync([], pending: [ pending ])
    entry = entries.sole
    assert entry.transaction.pending?

    sync([ @purchases.first ], pending: [])

    assert_equal entry, entries.sole
    assert_equal Date.new(2026, 10, 6), entry.reload.date
    assert_not entry.transaction.reload.pending?
  end

  test "dates a new pending purchase by its purchase date on a card already recognised" do
    sync([ @purchases.first ], pending: [ purchase("30.0", "2026-10-12", status: "PDNG") ])

    assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-12", 30.0 ] ], imported

    pending_entry = entries.find_by!(amount: 30)
    sync([ @purchases.first, purchase("30.0", "2026-10-12") ], pending: [])

    assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-12", 30.0 ] ], imported
    assert_not pending_entry.reload.transaction.pending?
  end

  test "moves an entry to a date that another entry is leaving" do
    chain = [
      purchase("9.0", "2026-09-01", value_date: "2026-10-01"),
      purchase("9.0", "2026-10-01", value_date: "2026-11-01")
    ]

    [ chain, chain.reverse ].each do |rows|
      entries.destroy_all
      store_as_before(rows)
      september = entries.find_by!(date: "2026-10-01")
      october = entries.find_by!(date: "2026-11-01")

      sync(rows)

      assert_equal 2, entries.count
      assert_equal Date.new(2026, 9, 1), september.reload.date
      assert_equal Date.new(2026, 10, 1), october.reload.date
    end
  end

  test "keeps equal purchases of the same day apart when their value_date differs" do
    [ nil, "tx-" ].each do |prefix|
      first, second = %w[2026-10-07 2026-10-08].map.with_index do |value_date, index|
        purchase("12.5", "2026-10-06", value_date: value_date).merge(transaction_id: prefix && "#{prefix}#{index}")
      end

      [ [ first, second ], [ second, first ] ].each do |rows|
        entries.destroy_all
        @card.update!(raw_transactions_payload: nil)

        2.times { rows.each { |row| sync([ row ]) } }

        assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-06", 12.5 ] ], imported
      end
    end
  end

  test "moves an entry whose purchase was also stored as a pending row that was never imported" do
    @item.update!(sync_start_date: Date.new(2026, 10, 5))
    pending = purchase("12.5", "2026-10-06", status: "PDNG").merge(_pending: true)
    booked = purchase("12.5", "2026-10-06", value_date: "2026-10-08")
    store_as_before([ pending, booked ])
    entry = entries.sole

    sync([ booked ])

    assert_equal [ entry ], entries.to_a
    assert_equal Date.new(2026, 10, 6), entry.reload.date
  end

  test "settles a pending purchase that turns out to be from before the start date" do
    @item.update!(sync_start_date: Date.new(2026, 10, 1))
    sync([], pending: [ purchase("9.0", "2026-09-28", status: "PDNG") ])
    entry = entries.sole

    sync([ purchase("9.0", "2026-09-28"), purchase("7.0", "2026-09-27") ], pending: [])

    assert_equal [ entry ], entries.to_a
    assert_equal Date.new(2026, 9, 28), entry.reload.date
    assert_not entry.transaction.reload.pending?
  end

  test "settles a purchase from before the start date when booking gives it an id" do
    @item.update!(sync_start_date: Date.new(2026, 10, 1))
    sync([], pending: [ purchase("9.0", "2026-09-28", status: "PDNG") ])
    entry = entries.sole
    booked = [ purchase("9.0", "2026-09-28").merge(transaction_id: "tx-1"),
               purchase("7.0", "2026-09-27").merge(transaction_id: "tx-2") ]

    2.times do
      sync(booked, pending: [])

      assert_equal [ entry ], entries.to_a
      assert_equal "enable_banking_tx-1", entry.reload.external_id
      assert_not entry.transaction.reload.pending?
    end
  end

  test "settles a pending purchase when booking adds a purchase date before the start date" do
    @item.update!(sync_start_date: Date.new(2026, 10, 1))

    [ nil, "tx-1" ].each do |transaction_id|
      entries.destroy_all
      @card.update!(raw_transactions_payload: nil)
      sync([], pending: [ purchase("9.0", nil, status: "PDNG") ])
      entry = entries.sole
      assert_equal Date.new(2026, 10, 1), entry.date

      2.times { sync([ purchase("9.0", "2026-09-28").merge(transaction_id: transaction_id) ], pending: []) }

      assert_equal [ entry ], entries.to_a
      assert_equal Date.new(2026, 9, 28), entry.reload.date
      assert_not entry.transaction.reload.pending?
    end
  end

  test "updates a stored purchase when the bank adds one of its dates" do
    { transaction_date: "2026-10-01", value_date: "2026-10-06" }.each do |missing_date, first_date|
      entries.destroy_all
      @card.update!(raw_transactions_payload: nil)
      sync([ @purchases.first.except(missing_date) ])
      entry = entries.sole
      assert_equal Date.parse(first_date), entry.date

      2.times { sync(@purchases) }

      assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-09", 48.07 ], [ "2026-10-14", 12.5 ] ], imported
      assert_equal Date.new(2026, 10, 6), entry.reload.date
    end
  end

  test "does not complete a stored purchase that has an identifier from another purchase" do
    [ :entry_reference, :transaction_id ].each do |identifier|
      entries.destroy_all
      @card.update!(raw_transactions_payload: nil)
      sync([ @purchases.first.merge(identifier => "first", transaction_date: nil) ])
      entry = entries.sole

      2.times { sync([ @purchases.last.merge(identifier => "last"), @purchases.first.merge(identifier => "first") ]) }

      assert_equal 2, entries.count
      assert_equal "enable_banking_first", entry.reload.external_id
    end
  end

  test "does not complete a stored purchase from one that is already stored" do
    sync([ @purchases.last ])
    sync([ @purchases.first.except(:transaction_date), @purchases.last ])

    2.times { sync([ @purchases.last ]) }

    assert_equal [ [ "2026-10-01", 12.5 ], [ "2026-10-14", 12.5 ] ], imported
  end

  test "locks the entries before checking that their date can change" do
    store_as_before([ @purchases.first.merge(transaction_id: "tx-1") ])
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| queries << payload[:sql] }

    sync([])

    update = queries.index { |sql| sql.match?(/UPDATE "entries" SET "date"/) }
    assert update
    assert queries.first(update).reverse.find { |sql| sql.match?(/SELECT "entries"\.\* FROM "entries"/) }.end_with?("FOR UPDATE")
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  test "leaves everything to the next sync when another one replaced the stored rows" do
    store_as_before(@purchases.first(2))
    before = entries.pluck(:id, :external_id, :date).sort
    replaced = @purchases.first(2) + [ purchase("5.0", "2026-10-15") ]

    sync(@purchases) { EnableBankingAccount.find(@card.id).update!(raw_transactions_payload: replaced) }

    assert_equal before, entries.where.not(amount: 5).pluck(:id, :external_id, :date).sort
    assert stored_rows.none? { |tx| tx.key?("_purchase_dated") }

    sync(@purchases)

    assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-09", 48.07 ], [ "2026-10-14", 12.5 ], [ "2026-10-15", 5.0 ] ], imported
  end

  test "falls back to value_date when the purchase date is not a real date" do
    invalid = [ purchase("8.0", "2026-10-06T99:99:99Z"), purchase("9.0", "2026-02-30") ]
    store_as_before(invalid)

    sync([ @purchases.first, *invalid ])

    assert_equal [ [ "2026-10-01", 8.0 ], [ "2026-10-01", 9.0 ], [ "2026-10-06", 12.5 ] ], imported
  end

  test "moves two entries dated on each other's purchase date" do
    rows = [ purchase("9.0", "2026-10-06", value_date: "2026-10-01"), purchase("9.0", "2026-10-01", value_date: "2026-10-06") ]
    store_as_before(rows)
    first = entries.find_by!(date: "2026-10-01")
    second = entries.find_by!(date: "2026-10-06")

    sync(rows)

    assert_equal 2, entries.count
    assert_equal Date.new(2026, 10, 6), first.reload.date
    assert_equal Date.new(2026, 10, 1), second.reload.date
  end

  test "keeps recognising the card when the bank stops sending a status" do
    sync(@purchases)
    ids = entries.pluck(:id, :external_id).sort

    2.times { sync(@purchases.map { |row| row.except(:status) }) }

    assert_equal ids, entries.pluck(:id, :external_id).sort
  end

  test "recognises a card whose booked rows have no status" do
    sync(@purchases.map { |row| row.except(:status) })

    assert_equal [ [ "2026-10-06", 12.5 ], [ "2026-10-09", 48.07 ], [ "2026-10-14", 12.5 ] ], imported
  end

  test "corrects the date of an entry that had claimed a pending one" do
    store_as_before([ @purchases.first ])
    claim_pending(entries.sole)

    sync([ @purchases.first ])

    assert_equal [ [ "2026-10-06", 12.5 ] ], imported
  end

  test "keeps the date an entry took from the pending one it claimed" do
    store_as_before([ @purchases.first ])
    entries.sole.update!(date: "2026-10-05")
    claim_pending(entries.sole)

    sync([ @purchases.first ])

    assert_equal [ [ "2026-10-05", 12.5 ] ], imported
  end

  test "corrects the date of an imported purchase made before the start date" do
    @item.update!(sync_start_date: Date.new(2026, 10, 1))
    store_as_before([ purchase("9.0", "2026-09-28") ])
    assert_equal [ [ "2026-10-01", 9.0 ] ], imported

    sync([])

    assert_equal [ [ "2026-09-28", 9.0 ] ], imported
  end

  test "does not import again a stored row already merged into another entry" do
    pending = purchase("30.0", "2026-10-12", status: "PDNG", remittance: "HOLD").merge(_pending: true)
    pending_id = EnableBankingEntry::Processor.compute_external_id(pending)

    {
      "manual_merge" => [ { "merged_from_external_id" => pending_id, "source" => "enable_banking" } ],
      "auto_claimed_pending_ids" => [ pending_id ],
      "superseded_external_ids" => [ pending_id ]
    }.each do |key, value|
      entries.destroy_all
      store_as_before([ @purchases.first ])
      entry = entries.sole
      entry.transaction.update!(extra: entry.transaction.extra.merge(key => value))
      @card.update!(raw_transactions_payload: [ @purchases.first, pending ])

      sync([ @purchases.first ], pending: [])

      assert_equal [ entry ], entries.to_a, key
    end
  end

  test "does not change a card whose booked rows have a booking_date" do
    booked = purchase("12.5", "2026-10-06").merge(booking_date: "2026-10-08")
    pending = purchase("30.0", "2026-10-12", status: "PDNG", value_date: "2026-10-15")

    sync([ booked ], pending: [ pending ])

    assert_equal [ [ "2026-10-08", 12.5 ], [ "2026-10-15", 30.0 ] ], imported
    assert stored_rows.none? { |tx| tx.key?("_purchase_dated") }
  end

  test "does not change accounts other than cards" do
    @card.update!(account_type: "CACC")

    sync([ @purchases.first ])

    assert_equal [ [ "2026-10-01", 12.5 ] ], imported
    assert stored_rows.none? { |tx| tx.key?("_purchase_dated") }
  end

  private
    def purchase(amount, transaction_date, value_date: "2026-10-01", status: "BOOK", remittance: "EXAMPLE COFFEE SHOP")
      {
        entry_reference: nil,
        transaction_id: nil,
        status: status,
        booking_date: nil,
        value_date: value_date,
        transaction_date: transaction_date,
        transaction_amount: { amount: amount, currency: "EUR" },
        credit_debit_indicator: "DBIT",
        remittance_information: [ remittance ]
      }
    end

    def importer
      EnableBankingItem::Importer.new(@item, enable_banking_provider: mock())
    end

    # @yield while the bank is being asked, after the stored rows were read
    def sync(booked, pending: nil, &during_fetch)
      importer.tap do |importer|
        importer.stubs(:include_pending?).returns(!pending.nil?)
        importer.stubs(:fetch_paginated_transactions)
          .with(anything, has_entries(transaction_status: "BOOK")).returns([ booked.map(&:deep_dup), false ])
        importer.stubs(:fetch_paginated_transactions)
          .with(anything, has_entries(transaction_status: "PDNG")).returns([ pending.to_a.map(&:deep_dup), false ])
        @card.reload.raw_transactions_payload
        during_fetch&.call
        result = importer.send(:fetch_and_store_transactions, @card)
        assert result[:success], result.inspect
      end
      process
    end

    # The state left by a sync that dated these rows by value_date.
    def store_as_before(rows)
      @card.update!(raw_transactions_payload: rows)
      process
    end

    def claim_pending(entry)
      extra = entry.transaction.extra.merge("auto_claimed_pending_ids" => [ "enable_banking_hold" ])
      entry.transaction.update!(extra: extra)
    end

    def process
      result = EnableBankingAccount::Transactions::Processor.new(@card.reload).process
      assert result[:success], result.inspect
    end

    def entries
      @account.entries.where(source: "enable_banking")
    end

    def imported
      entries.map { |entry| [ entry.date.iso8601, entry.amount.to_f ] }.sort
    end

    def stored_rows
      @card.reload.raw_transactions_payload
    end
end
