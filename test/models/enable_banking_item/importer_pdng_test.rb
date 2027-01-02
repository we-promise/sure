require "test_helper"

class EnableBankingItem::ImporterPdngTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)

    @enable_banking_item = EnableBankingItem.create!(
      family: @family,
      name: "Test EB",
      country_code: "FR",
      application_id: "test_app_id",
      client_certificate: "test_cert",
      session_id: "test_session",
      session_expires_at: 1.day.from_now,
      sync_start_date: Date.new(2026, 3, 1)
    )
    @enable_banking_account = EnableBankingAccount.create!(
      enable_banking_item: @enable_banking_item,
      name: "Compte courant",
      uid: "hash_abc123",
      account_id: "uuid-1234-5678-abcd",
      currency: "EUR"
    )
    AccountProvider.create!(account: @account, provider: @enable_banking_account)

    @mock_provider = mock()
    @importer = EnableBankingItem::Importer.new(@enable_banking_item, enable_banking_provider: @mock_provider)
  end

  # --- Post-fetch date filtering ---

  test "filters out transactions before sync_start_date" do
    old_tx = {
      entry_reference: "old_ref",
      transaction_id: nil,
      booking_date: "2024-01-15",  # Before sync_start_date of 2026-03-01
      transaction_amount: { amount: "50.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }
    recent_tx = {
      entry_reference: "recent_ref",
      transaction_id: nil,
      booking_date: "2026-03-10",
      transaction_amount: { amount: "30.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }

    result = @importer.send(:filter_transactions_by_date, [ old_tx, recent_tx ], Date.new(2026, 3, 1))

    assert_equal 1, result.count
    assert_equal "recent_ref", result.first[:entry_reference]
  end

  test "uses value_date when booking_date is absent for filtering" do
    tx_only_value_date = {
      entry_reference: "vd_ref",
      transaction_id: nil,
      value_date: "2024-06-01",  # Before sync_start_date
      transaction_amount: { amount: "10.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }

    result = @importer.send(:filter_transactions_by_date, [ tx_only_value_date ], Date.new(2026, 3, 1))

    assert_equal 0, result.count
  end

  test "skips a blank booking_date for filtering, as the entry's date does" do
    tx_blank_booking_date = {
      entry_reference: "blank_bd_ref",
      transaction_id: nil,
      booking_date: "",
      value_date: "2026-02-01",  # Before sync_start_date
      transaction_amount: { amount: "10.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }

    result = @importer.send(:filter_transactions_by_date, [ tx_blank_booking_date ], Date.new(2026, 3, 1))

    assert_empty result
  end

  test "keeps transactions with no date (cannot determine, keep to avoid data loss)" do
    tx_no_date = {
      entry_reference: "nodate_ref",
      transaction_id: nil,
      transaction_amount: { amount: "10.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }

    result = @importer.send(:filter_transactions_by_date, [ tx_no_date ], Date.new(2026, 3, 1))

    assert_equal 1, result.count
  end

  test "keeps transactions on exactly sync_start_date" do
    boundary_tx = {
      entry_reference: "boundary_ref",
      transaction_id: nil,
      booking_date: "2026-03-01",  # Exactly on sync_start_date
      transaction_amount: { amount: "10.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }

    result = @importer.send(:filter_transactions_by_date, [ boundary_tx ], Date.new(2026, 3, 1))

    assert_equal 1, result.count
  end

  # --- PDNG transaction tagging ---

  test "tags PDNG transactions with pending: true in extra" do
    pdng_tx = {
      entry_reference: "pdng_ref",
      transaction_id: "pdng_txn",
      booking_date: Date.current.to_s,
      transaction_amount: { amount: "20.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "PDNG"
    }

    result = @importer.send(:tag_as_pending, [ pdng_tx ])

    assert_equal true, result.first[:_pending]
  end

  test "tags all passed transactions regardless of status (caller is responsible for filtering)" do
    # tag_as_pending blindly marks everything passed to it.
    # The caller (fetch_and_store_transactions) is responsible for only passing PDNG transactions.
    any_tx = {
      entry_reference: "any_ref",
      transaction_id: "any_txn",
      booking_date: Date.current.to_s,
      transaction_amount: { amount: "20.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }

    result = @importer.send(:tag_as_pending, [ any_tx ])

    assert_equal true, result.first[:_pending]
  end

  # --- identification_hashes matching ---

  test "find_enable_banking_account_by_hash uses identification_hashes for matching" do
    # Account already exists with uid = identification_hash
    @enable_banking_account.update!(identification_hashes: [ "hash_abc123", "hash_old_xyz" ])

    # Lookup by a secondary hash that is in identification_hashes
    found = @importer.send(:find_enable_banking_account_by_hash, "hash_old_xyz")

    assert_equal @enable_banking_account.id, found.id
  end

  # --- fetch_and_store_transactions behavior ---

  test "fetch_and_store_transactions tags PDNG transaction as pending when include_pending is true" do
    @importer.stubs(:include_pending?).returns(true)

    # Some ASPSPs ignore transaction_status=BOOK and return PDNG transactions anyway.
    tx = {
      entry_reference: "tx_ref",
      transaction_id: "tx_id",
      booking_date: "2026-03-05",
      transaction_amount: { amount: "10.00", currency: "EUR" },
      status: "PDNG"
    }

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [ tx ], false ])
    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "PDNG")).returns([ [ tx ], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    stored = @enable_banking_account.raw_transactions_payload
    assert_equal 1, stored.size
    assert_equal true, stored.first.with_indifferent_access[:_pending]
  end

  test "fetch_and_store_transactions filters out PDNG transaction when include_pending is false" do
    @importer.stubs(:include_pending?).returns(false)

    # If include_pending is false, we must reject any PDNG transactions returned in the BOOK fetch.
    tx = {
      entry_reference: "tx_ref",
      transaction_id: "tx_id",
      booking_date: "2026-03-05",
      transaction_amount: { amount: "10.00", currency: "EUR" },
      status: "PDNG"
    }

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [ tx ], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    assert_equal [], @enable_banking_account.raw_transactions_payload
  end

  test "fetch_and_store_transactions tags unidentified hold with BOOK status as pending when include_pending is true" do
    @importer.stubs(:include_pending?).returns(true)

    hold_tx = {
      entry_reference: nil,
      transaction_id: nil,
      booking_date: "2026-08-01",
      transaction_amount: { amount: "26.57", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      creditor: nil,
      remittance_information: [ "5168XXXXXXXX1234" ],
      status: "BOOK"
    }

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [ hold_tx ], false ])
    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "PDNG")).returns([ [], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    stored = @enable_banking_account.raw_transactions_payload
    assert_equal 1, stored.size
    assert_equal true, stored.first.with_indifferent_access[:_pending]
  end

  test "fetch_and_store_transactions filters out unidentified hold with BOOK status when include_pending is false" do
    @importer.stubs(:include_pending?).returns(false)

    hold_tx = {
      entry_reference: nil,
      transaction_id: nil,
      booking_date: "2026-08-01",
      transaction_amount: { amount: "26.57", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      creditor: nil,
      remittance_information: [ "5168XXXXXXXX1234" ],
      status: "BOOK"
    }

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [ hold_tx ], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    assert_equal [], @enable_banking_account.raw_transactions_payload
  end

  test "fetch_and_store_transactions prunes cached unidentified holds from existing transactions when include_pending is false" do
    @importer.stubs(:include_pending?).returns(false)

    cached_hold = {
      entry_reference: nil,
      transaction_id: nil,
      booking_date: "2026-08-01",
      transaction_amount: { amount: "26.57", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      creditor: nil,
      remittance_information: [ "5168XXXXXXXX1234" ],
      status: "BOOK"
    }
    cached_settled = {
      entry_reference: "settled_ref",
      transaction_id: "tx_123",
      booking_date: "2026-08-01",
      transaction_amount: { amount: "50.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      status: "BOOK"
    }

    @enable_banking_account.upsert_enable_banking_transactions_snapshot!([ cached_hold, cached_settled ])

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    stored = @enable_banking_account.raw_transactions_payload
    assert_equal 1, stored.size
    assert_equal "settled_ref", stored.first.with_indifferent_access[:entry_reference]
  end

  test "fetch_and_store_transactions replaces a stored row the ASPSP redelivers with corrected data" do
    @importer.stubs(:include_pending?).returns(false)
    # Inside the 30-day window determine_sync_start_date uses once rows are stored.
    recent_booking_date = 5.days.ago.to_date.iso8601
    row = ->(reference, remittance) {
      {
        entry_reference: reference,
        transaction_id: "id_#{reference}",
        booking_date: recent_booking_date,
        transaction_amount: { amount: "10.00", currency: "EUR" },
        credit_debit_indicator: "DBIT",
        remittance_information: [ remittance ],
        status: "BOOK"
      }
    }

    @enable_banking_account.update!(raw_transactions_payload: [ row.call("first", "Rent"), row.call("second", "Old text") ])

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK"))
      .returns([ [ row.call("third", "New"), row.call("second", "Corrected text") ], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    stored = @enable_banking_account.reload.raw_transactions_payload.map(&:with_indifferent_access)
    assert_equal %w[first second third], stored.map { |tx| tx[:entry_reference] },
      "stored rows keep their order and new rows are appended"
    assert_equal [ "Corrected text" ], stored.second[:remittance_information]
  end

  test "fetch_and_store_transactions skips the snapshot write when a refetch changes nothing" do
    @importer.stubs(:include_pending?).returns(false)
    recent_booking_date = 5.days.ago.to_date.iso8601
    stored_tx = {
      entry_reference: "tx_ref",
      transaction_id: "tx_id",
      booking_date: recent_booking_date,
      transaction_amount: { amount: "10.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      creditor_account: { iban: "DE89370400440532013000" }, # pipelock:ignore IBAN
      status: "BOOK"
    }
    @enable_banking_account.update!(raw_transactions_payload: [ stored_tx ])
    @enable_banking_account.reload

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [ stored_tx.deep_dup ], false ])
    @enable_banking_account.expects(:upsert_enable_banking_transactions_snapshot!).never

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
  end

  test "fetch_and_store_transactions keeps a stored booked row when a pending row redelivers its ids" do
    @importer.stubs(:include_pending?).returns(true)
    booked = {
      entry_reference: "r1",
      transaction_id: "t1",
      booking_date: 5.days.ago.to_date.iso8601,
      transaction_amount: { amount: "10.00", currency: "EUR" },
      credit_debit_indicator: "DBIT",
      remittance_information: [ "Booked" ],
      status: "BOOK"
    }
    @enable_banking_account.update!(raw_transactions_payload: [ booked ])

    pending = booked.merge(remittance_information: [ "Pending" ], status: "PDNG")
    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "PDNG")).returns([ [ pending ], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    stored = @enable_banking_account.reload.raw_transactions_payload.map(&:with_indifferent_access)
    assert_equal 1, stored.size
    assert_equal [ "Booked" ], stored.first[:remittance_information]
    assert_not stored.first[:_pending]
  end

  test "fetch_and_store_transactions keeps a reference-less stored row when a row on another date reuses its transaction_id" do
    @importer.stubs(:include_pending?).returns(false)
    row = ->(days_ago, amount) {
      {
        transaction_id: "reused",
        booking_date: days_ago.days.ago.to_date.iso8601,
        transaction_amount: { amount: amount, currency: "EUR" },
        credit_debit_indicator: "DBIT",
        status: "BOOK"
      }
    }
    @enable_banking_account.update!(raw_transactions_payload: [ row.call(10, "10.00") ])

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK"))
      .returns([ [ row.call(3, "25.00") ], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    stored = @enable_banking_account.reload.raw_transactions_payload.map(&:with_indifferent_access)
    assert_includes stored.map { |tx| tx.dig(:transaction_amount, :amount) }, "10.00",
      "the older movement is not overwritten by a row that only shares its transaction_id"
  end

  test "fetch_and_store_transactions replaces a reference-less stored row redelivered on the same date" do
    @importer.stubs(:include_pending?).returns(false)
    row = ->(remittance) {
      {
        transaction_id: "only_id",
        booking_date: 5.days.ago.to_date.iso8601,
        transaction_amount: { amount: "10.00", currency: "EUR" },
        credit_debit_indicator: "DBIT",
        remittance_information: [ remittance ],
        status: "BOOK"
      }
    }
    @enable_banking_account.update!(raw_transactions_payload: [ row.call("Old text") ])

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK"))
      .returns([ [ row.call("Corrected text") ], false ])

    result = @importer.send(:fetch_and_store_transactions, @enable_banking_account)

    assert result[:success]
    stored = @enable_banking_account.reload.raw_transactions_payload.map(&:with_indifferent_access)
    assert_equal [ [ "Corrected text" ] ], stored.map { |tx| tx[:remittance_information] }
  end

  # --- STET deferred-debit cards (OTHR) ---

  test "fetch_and_store_transactions stores a credit card's OTHR purchases as booked rows, dated by their purchase date" do
    travel_to Date.new(2026, 3, 31) # inside the cycle these purchases belong to
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    purchases = [
      othr_purchase("20260302-00000000001", "2026-03-02"),
      othr_purchase("20260302-00000000002", "2026-03-02"),
      othr_purchase("20260309-00000000003", "2026-03-09")
    ]

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ purchases, false ])

    result = @importer.send(:fetch_and_store_transactions, card)

    assert result[:success]
    stored = card.reload.raw_transactions_payload.map(&:with_indifferent_access)
    # Same merchant and amount, twice the same day and once a week later: all
    # kept, neither collapsed on content nor on the cycle's shared value_date.
    assert_equal %w[20260302-00000000001 20260302-00000000002 20260309-00000000003], stored.map { |tx| tx[:entry_reference] }.sort
    assert stored.none? { |tx| tx[:_pending] }
  end

  test "a card's first OTHR purchases let its negative available balance replace the previous cycle's closed balance" do
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card
    purchase = othr_purchase("20260302-00000000010", 5.days.ago.to_date.iso8601)

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [ purchase ], false ])
    @mock_provider.stubs(:get_account_balances).returns(
      balances: [
        { balance_type: "ITAV", reference_date: Date.current.end_of_month.iso8601, balance_amount: { amount: "-4.50", currency: "EUR" } },
        { balance_type: "PRCD", reference_date: Date.current.prev_month.end_of_month.iso8601, balance_amount: { amount: "-1500.00", currency: "EUR" } }
      ]
    )

    assert @importer.send(:fetch_and_store_transactions, card)[:success]
    assert @importer.send(:fetch_and_update_balance, card)

    assert_equal BigDecimal("-4.50"), card.reload.current_balance
  end

  test "fetch_and_store_transactions asks for OTHR purchases with pending sync off" do
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card
    purchase = othr_purchase("20260302-00000000004", 5.days.ago.to_date.iso8601)

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.expects(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).never
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [ purchase ], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    assert_equal [ "20260302-00000000004" ], card.reload.raw_transactions_payload.map { |tx| tx["entry_reference"] }
  end

  test "fetch_and_store_transactions tags a card that delivers OTHR purchases as deferred debit, stored rows included" do
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card
    old_booking = othr_purchase("20260302-00000000007", 40.days.ago.to_date.iso8601)
      .merge(status: "BOOK", booking_date: 35.days.ago.to_date.iso8601)
    card.update!(raw_transactions_payload: [ old_booking ])
    booking = othr_purchase("20260302-00000000008", 10.days.ago.to_date.iso8601)
      .merge(status: "BOOK", booking_date: 5.days.ago.to_date.iso8601)
    purchase = othr_purchase("20260302-00000000009", 3.days.ago.to_date.iso8601)

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [ booking ], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [ purchase ], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    stored = card.reload.raw_transactions_payload
    assert_equal 3, stored.size
    assert stored.all? { |tx| tx["_deferred_debit"] }
  end

  test "fetch_and_store_transactions leaves out OTHR rows that are not deferred-debit purchases" do
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card
    purchase = othr_purchase("20260302-00000000013", 5.days.ago.to_date.iso8601)
    others = [
      purchase.merge(entry_reference: "booked", booking_date: 4.days.ago.to_date.iso8601),
      purchase.merge(entry_reference: "no_settlement", value_date: nil),
      purchase.merge(entry_reference: "settled_before", value_date: 6.days.ago.to_date.iso8601)
    ]

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ others + [ purchase ], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    assert_equal [ "20260302-00000000013" ], card.reload.raw_transactions_payload.map { |tx| tx["entry_reference"] }
  end

  test "fetch_and_store_transactions does not ask for OTHR outside France" do
    @enable_banking_item.update!(country_code: "PL")
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.expects(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).never

    assert @importer.send(:fetch_and_store_transactions, card)[:success]
  end

  test "fetch_and_store_transactions does not tag a card without OTHR purchases" do
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card
    booking = othr_purchase("20260302-00000000010", 10.days.ago.to_date.iso8601)
      .merge(status: "BOOK", booking_date: 8.days.ago.to_date.iso8601)

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [ booking ], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    assert card.reload.raw_transactions_payload.none? { |tx| tx["_deferred_debit"] }
  end

  test "fetch_and_store_transactions excludes an OTHR purchase a complete OTHR response no longer has" do
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    cancelled = othr_purchase("20260302-00000000005", 5.days.ago.to_date.iso8601)
    card.update!(raw_transactions_payload: [ cancelled ])
    entry = create_card_entry("enable_banking_20260302-00000000005")

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    assert_empty card.reload.raw_transactions_payload
    # Marked, so the purchase comes back if the ASPSP delivers it again.
    assert entry.reload.auto_excluded_pending?
  end

  test "fetch_and_store_transactions keeps stored OTHR purchases when the OTHR response was cut short" do
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    purchase = othr_purchase("20260302-00000000006", 5.days.ago.to_date.iso8601)
    card.update!(raw_transactions_payload: [ purchase ])
    entry = create_card_entry("enable_banking_20260302-00000000006")

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [], true ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    assert_equal [ "20260302-00000000006" ], card.reload.raw_transactions_payload.map { |tx| tx["entry_reference"] }
    assert_not entry.reload.excluded?
  end

  test "fetch_and_store_transactions drops an OTHR purchase once it is booked with the same entry_reference" do
    travel_to Date.new(2026, 3, 31) # inside the cycle these purchases belong to
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    purchase = othr_purchase("20260302-00000000001", "2026-03-02")
    booked = purchase.merge(status: "BOOK", booking_date: "2026-03-31")
    card.update!(raw_transactions_payload: [ purchase ])
    entry = create_card_entry("enable_banking_20260302-00000000001")

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [ booked ], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [ purchase ], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    stored = card.reload.raw_transactions_payload.map(&:with_indifferent_access)
    assert_equal [ "BOOK" ], stored.map { |tx| tx[:status] }
    # The booked row keeps the purchase's id, so its entry is updated in place.
    assert_not entry.reload.excluded?
  end

  test "fetch_and_store_transactions drops a settled PDNG row in the sync that books an OTHR purchase" do
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    day = 5.days.ago.to_date.iso8601
    purchase = othr_purchase("A", day)
    pending = othr_purchase("B", day).merge(status: "PDNG", value_date: day, _pending: true)
    card.update!(raw_transactions_payload: [ purchase, pending ])
    booked = [
      purchase.merge(status: "BOOK", booking_date: day),
      # Booked under a new id and description: only its entry_reference matches.
      othr_purchase("B", day).merge(status: "BOOK", booking_date: day, transaction_id: "NEW", remittance_information: [ "CB SETTLED" ])
    ]

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ booked, false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]
    assert_equal %w[BOOK BOOK], card.reload.raw_transactions_payload.map { |tx| tx["status"] }
  end

  test "OTHR purchases sharing a transaction_id settle and are cancelled one by one" do
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card
    day = 5.days.ago.to_date.iso8601
    first, second, third = %w[A B C].map { |ref| othr_purchase(ref, day).merge(transaction_id: "SHARED") }
    booked_first = first.merge(status: "BOOK", booking_date: day)
    visible_references = lambda do
      EnableBankingAccount::Transactions::Processor.new(card.reload).process
      accounts(:credit_card).entries.where(source: "enable_banking", excluded: false)
        .map { |entry| entry.entryable.provider_entry_reference }.sort
    end

    [
      [ [], [ first, second, third ], %w[A B C] ],
      [ [ booked_first ], [ second, third ], %w[A B C] ],
      [ [ booked_first ], [ third ], %w[A C] ]
    ].each do |book_rows, othr_rows, expected|
      @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ book_rows, false ])
      @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ othr_rows, false ])

      assert @importer.send(:fetch_and_store_transactions, card)[:success]
      assert_equal expected, visible_references.call
    end
  end

  test "OTHR purchases booked under a new transaction_id keep their entries and the user's edits" do
    @importer.stubs(:include_pending?).returns(false)
    card = link_credit_card
    day = 5.days.ago.to_date.iso8601
    first, second, cancelled = %w[A B C].map { |ref| othr_purchase(ref, day) }
    # Booked under one transaction_id, which is not guaranteed unique.
    booked = [ first, second ].map { |tx| tx.merge(status: "BOOK", booking_date: day, transaction_id: "NEW") }
    sync = lambda do |book_rows, othr_rows|
      @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ book_rows, false ])
      @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ othr_rows, false ])
      assert @importer.send(:fetch_and_store_transactions, card)[:success]
      EnableBankingAccount::Transactions::Processor.new(card.reload).process
    end
    entries = accounts(:credit_card).entries.where(source: "enable_banking")

    sync.call([], [ first, second, cancelled ])
    entry_a, entry_b, entry_c = %w[A B C].map { |ref| entries.find_by!(external_id: "enable_banking_#{ref}") }
    entry_a.update!(notes: "Team lunch", user_modified: true)

    2.times do
      sync.call(booked, [])

      assert_equal [ entry_a, entry_b ].map(&:id).sort, entries.where(excluded: false).pluck(:id).sort
      assert_equal "Team lunch", entry_a.reload.notes
      assert_equal %w[A B], [ entry_a, entry_b ].map { |entry| entry.reload.entryable.provider_entry_reference }
      assert entry_c.reload.auto_excluded_pending?
    end
  end

  test "fetch_and_store_transactions continues when the ASPSP rejects OTHR, leaving the pending set complete" do
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR"))
      .raises(Provider::EnableBanking::EnableBankingError.new("unsupported", :validation_error))

    assert_difference -> { DebugLogEntry.where(category: "provider_sync_error", level: "info").count }, 1 do
      assert @importer.send(:fetch_and_store_transactions, card)[:success]
    end
    assert_not_includes @importer.send(:pending_set_incomplete), card.id
  end

  test "fetch_and_store_transactions fails when the ASPSP rejects the OTHR request's period" do
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).raises(
      Provider::EnableBanking::EnableBankingError.new("period", :validation_error, response_data: { error: "WRONG_TRANSACTIONS_PERIOD" })
    )

    assert_no_difference -> { DebugLogEntry.where(category: "provider_sync_error", level: "info").count } do
      assert_not @importer.send(:fetch_and_store_transactions, card)[:success]
    end
  end

  test "fetch_and_store_transactions drops OTHR purchases older than a cycle on a first sync without a start date" do
    @enable_banking_item.update!(sync_start_date: nil)
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    # The ASPSP ignored date_from.
    stale = othr_purchase("20260302-00000000011", 60.days.ago.to_date.iso8601)
    current = othr_purchase("20260302-00000000012", 10.days.ago.to_date.iso8601)

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "OTHR")).returns([ [ stale, current ], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    assert_equal [ "20260302-00000000012" ], card.reload.raw_transactions_payload.map { |tx| tx["entry_reference"] }
  end

  test "fetch_and_store_transactions asks for a whole cycle of OTHR purchases on an incremental sync" do
    @enable_banking_item.update!(sync_start_date: nil)
    @enable_banking_item.stubs(:last_synced_at).returns(1.day.ago)
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    stored = othr_purchase("20260302-00000000009", 2.days.ago.to_date.iso8601).merge(status: "BOOK", booking_date: 2.days.ago.to_date.iso8601)
    card.update!(raw_transactions_payload: [ stored ])
    # Older than the incremental window (a week before the last sync), still in the cycle.
    purchase = othr_purchase("20260302-00000000010", 20.days.ago.to_date.iso8601)
    cycle_start = EnableBankingEntry::Processor::DEFERRED_DEBIT_CYCLE_DAYS.days.ago.to_date

    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.expects(:fetch_paginated_transactions)
      .with(card, has_entries(transaction_status: "OTHR", start_date: cycle_start)).returns([ [ purchase ], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]

    stored_refs = card.reload.raw_transactions_payload.map { |tx| tx["entry_reference"] }
    assert_includes stored_refs, "20260302-00000000010"
  end

  test "fetch_and_store_transactions asks for one cycle of OTHR purchases when the first fetch reaches further back" do
    sync_start = 1.year.ago.to_date
    @enable_banking_item.update!(sync_start_date: sync_start)
    @importer.stubs(:include_pending?).returns(true)
    card = link_credit_card
    cycle_start = EnableBankingEntry::Processor::DEFERRED_DEBIT_CYCLE_DAYS.days.ago.to_date

    @importer.expects(:fetch_paginated_transactions)
      .with(card, has_entries(transaction_status: "BOOK", start_date: sync_start)).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(card, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    # A date_from beyond what the ASPSP serves without SCA would be rejected.
    @importer.expects(:fetch_paginated_transactions)
      .with(card, has_entries(transaction_status: "OTHR", start_date: cycle_start)).returns([ [], false ])

    assert @importer.send(:fetch_and_store_transactions, card)[:success]
  end

  test "fetch_and_store_transactions does not ask for OTHR on a depository account" do
    @importer.stubs(:include_pending?).returns(true)

    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "BOOK")).returns([ [], false ])
    @importer.stubs(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "PDNG")).returns([ [], false ])
    @importer.expects(:fetch_paginated_transactions).with(@enable_banking_account, has_entries(transaction_status: "OTHR")).never

    assert @importer.send(:fetch_and_store_transactions, @enable_banking_account)[:success]
  end

  private

    def link_credit_card
      card = EnableBankingAccount.create!(
        enable_banking_item: @enable_banking_item,
        name: "Carte à débit différé",
        uid: "hash_card",
        account_id: "uuid-card",
        currency: "EUR"
      )
      AccountProvider.create!(account: accounts(:credit_card), provider: card)
      card
    end

    def create_card_entry(external_id)
      accounts(:credit_card).entries.create!(
        name: "CB BOULANGERIE", date: 5.days.ago.to_date, amount: 4.5, currency: "EUR",
        external_id: external_id, source: "enable_banking", entryable: Transaction.new
      )
    end

    def othr_purchase(entry_reference, transaction_date)
      {
        entry_reference: entry_reference,
        transaction_id: nil,
        status: "OTHR",
        booking_date: nil,
        transaction_date: transaction_date,
        value_date: Date.parse(transaction_date).end_of_month.iso8601,
        transaction_amount: { amount: "4.50", currency: "EUR" },
        credit_debit_indicator: "DBIT",
        creditor: { name: "BOULANGERIE" },
        remittance_information: [ "CB BOULANGERIE" ]
      }
    end
end
