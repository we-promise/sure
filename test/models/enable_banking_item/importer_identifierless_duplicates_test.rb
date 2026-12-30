require "test_helper"

class EnableBankingItem::ImporterIdentifierlessDuplicatesTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @account.update!(currency: "EUR")
    @item = EnableBankingItem.create!(
      family: @account.family,
      name: "Test bank",
      country_code: "FR",
      application_id: "test_app_id",
      client_certificate: "test_cert",
      session_id: "test_session",
      session_expires_at: 1.day.from_now,
      sync_start_date: 1.month.ago.to_date
    )
    @provider_account = EnableBankingAccount.create!(
      enable_banking_item: @item,
      name: "Current account",
      uid: "test-identifierless-duplicates",
      account_id: "a3e2f9d1-1c4b-4a6e-9f2b-0d5c8e7a6b43",
      currency: "EUR"
    )
    AccountProvider.create!(account: @account, provider: @provider_account)

    @provider = mock()
    @provider.stubs(:get_session).returns(accounts: [ @provider_account.uid ])
    @provider.stubs(:get_account_balances).returns(
      balances: [ { balance_type: "CLBD", balance_amount: { amount: "100.00", currency: "EUR" } } ]
    )
    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "PDNG")).returns(transactions: [])
    @importer = EnableBankingItem::Importer.new(@item, enable_banking_provider: @provider)
  end

  test "imports two identical identifierless top-ups from one response as two entries" do
    # Revolut via Enable Banking omits both identifiers and can return two real
    # same-day top-ups of the same amount from the same counterparty. With no
    # extra timestamp discriminator, occurrence indices are the multiplicity
    # fallback: preserve both rows instead of collapsing them.
    rows = [ identifierless_top_up, identifierless_top_up ]
    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(transactions: rows)

    import_and_process

    entries = imported_entries.order(:external_id)
    assert_equal 2, entries.count
    assert_equal [ BigDecimal("-400.00") ], [ entries.sum(:amount) ]
    assert_equal 2, entries.pluck(:external_id).uniq.count
    assert_equal [ 0, 1 ], @provider_account.reload.raw_transactions_payload.map { |tx| tx["_content_occurrence"] }

    # A later sync merges the same two rows through their stable occurrence ids.
    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end
  end

  test "keeps occurrence ids attached to the same rows when response order changes" do
    # The extra transaction_date values distinguish these otherwise identical
    # movements, so a reordered response must not swap their occurrence ids.
    early = identifierless_top_up.merge(transaction_date: "#{Date.current}T12:32:00Z")
    late = identifierless_top_up.merge(transaction_date: "#{Date.current}T17:40:00Z")
    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(transactions: [ early, late ])

    import_and_process

    first_early = @provider_account.reload.raw_transactions_payload.find { |tx| tx["transaction_date"] == early[:transaction_date] }
    early_entry = imported_entries.find_by!(external_id: EnableBankingEntry::Processor.compute_external_id(first_early))
    early_entry.update!(notes: "Early movement")
    early_entry.mark_user_modified!

    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(transactions: [ late, early ])

    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end

    current_early = @provider_account.reload.raw_transactions_payload.find { |tx| tx["transaction_date"] == early[:transaction_date] }
    assert_equal first_early["_content_occurrence"], current_early["_content_occurrence"]
    assert_equal early_entry.id,
      imported_entries.find_by!(external_id: EnableBankingEntry::Processor.compute_external_id(current_early)).id
    assert_equal "Early movement", early_entry.reload.notes
  end

  test "keeps a later identifier on the occurrence that gains it" do
    early = identifierless_top_up.merge(transaction_date: "#{Date.current}T12:32:00Z")
    late = identifierless_top_up.merge(transaction_date: "#{Date.current}T17:40:00Z")
    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(transactions: [ early, late ])

    import_and_process

    first_rows = @provider_account.reload.raw_transactions_payload
    first_early = first_rows.find { |tx| tx["transaction_date"] == early[:transaction_date] }
    first_late = first_rows.find { |tx| tx["transaction_date"] == late[:transaction_date] }
    early_entry = imported_entries.find_by!(external_id: EnableBankingEntry::Processor.compute_external_id(first_early))
    late_entry = imported_entries.find_by!(external_id: EnableBankingEntry::Processor.compute_external_id(first_late))
    late_entry.update!(notes: "Late movement")
    late_entry.mark_user_modified!

    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK"))
             .returns(transactions: [ late.merge(entry_reference: "late-reference") ])

    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end

    assert_equal EnableBankingEntry::Processor.compute_external_id(first_early), early_entry.reload.external_id
    assert_equal "enable_banking_late-reference", late_entry.reload.external_id
    assert_equal "Late movement", late_entry.notes
  end

  test "pairs identical occurrences with new identifiers deterministically" do
    # These rows have no timestamp discriminator, so occurrence order plus the
    # canonical new-identifier order is the fallback; response order is not.
    raw = identifierless_top_up
    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(transactions: [ raw, raw ])

    import_and_process

    first_rows = @provider_account.reload.raw_transactions_payload
    first_entry = imported_entries.find_by!(external_id: EnableBankingEntry::Processor.compute_external_id(first_rows.first))
    second_entry = imported_entries.find_by!(external_id: EnableBankingEntry::Processor.compute_external_id(first_rows.second))
    first_entry.update!(notes: "First occurrence")
    first_entry.mark_user_modified!

    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(
      transactions: [ raw.merge(entry_reference: "reference-b"), raw.merge(entry_reference: "reference-a") ]
    )

    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end

    assert_equal "enable_banking_reference-a", first_entry.reload.external_id
    assert_equal "enable_banking_reference-b", second_entry.reload.external_id
    assert_equal "First occurrence", first_entry.notes

    @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(
      transactions: [ raw.merge(entry_reference: "reference-a"), raw.merge(entry_reference: "reference-b") ]
    )
    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end
    assert_equal "First occurrence", first_entry.reload.notes
  end

  test "keeps two entries when the only returned twin gains an identifier and a changed field" do
    raw = identifierless_top_up
    stub_booked(raw, raw)
    import_and_process

    first = raw.merge(entry_reference: "reference-a", balance_after_transaction: { amount: "300.00" })
    stub_booked(first)
    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end

    stub_booked(first, raw.merge(entry_reference: "reference-b", balance_after_transaction: { amount: "500.00" }))
    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end
    assert_equal [ "enable_banking_reference-a", "enable_banking_reference-b" ], imported_entries.pluck(:external_id).sort
  end

  test "a later twin gaining an identifier and a changed field claims its own entry" do
    early, late = timed_twins
    stub_booked(early, late)
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)

    stub_booked(late.merge(entry_reference: "late-reference", value_date: Date.yesterday.to_s))
    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end

    assert_equal "enable_banking_late-reference", late_entry.reload.external_id
    assert_not_equal "enable_banking_late-reference", early_entry.reload.external_id
  end

  test "an earlier twin gaining an identifier claims its own entry" do
    early, late = timed_twins
    stub_booked(early, late)
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)
    late_entry.update!(notes: "Late movement")
    late_entry.mark_user_modified!

    stub_booked(early.merge(entry_reference: "early-reference"), late)
    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end

    assert_equal "enable_banking_early-reference", early_entry.reload.external_id
    assert_equal late_entry.id, entry_at(late).id
    assert_equal "Late movement", late_entry.reload.notes
  end

  test "a pending copy of a booked row does not take over the booked entry" do
    @importer.stubs(:include_pending?).returns(true)
    raw = identifierless_top_up.merge(credit_debit_indicator: "DBIT")
    stub_booked(raw)
    import_and_process
    booked = imported_entries.sole

    stub_booked(raw, raw.merge(status: "PDNG"))
    stub_available_balance("100.00")
    import_and_process

    assert_not booked.reload.transaction.pending?
    assert_equal 2, imported_entries.count
    assert_equal BigDecimal("300.00"), @provider_account.reload.current_balance

    stub_booked(raw)
    import_and_process

    assert_equal [ booked.id ], imported_entries.reject { |entry| entry.transaction.pending? }.map(&:id)
  end

  test "identical pending rows all settle into booked rows that gain identifiers" do
    @importer.stubs(:include_pending?).returns(true)
    raw = identifierless_top_up
    stub_booked
    stub_pending(*3.times.map { raw.merge(status: "PDNG") })
    import_and_process
    assert_equal 3, imported_entries.count
    pending_ids = imported_entries.pluck(:id).sort

    stub_pending
    stub_booked(*%w[a b c].map { |suffix| raw.merge(entry_reference: "reference-#{suffix}") })
    import_and_process

    assert_equal pending_ids, imported_entries.pluck(:id).sort
    assert imported_entries.none? { |entry| entry.transaction.pending? }

    # The stored pending rows must not come back on a later sync.
    assert_no_difference -> { imported_entries.count } do
      import_and_process
    end
  end

  test "an already booked row leaves the other pending twin for the next booked row" do
    @importer.stubs(:include_pending?).returns(true)
    raw = identifierless_top_up
    pending = raw.merge(status: "PDNG")
    yesterday = Date.yesterday.to_s
    other = pending.merge(booking_date: yesterday, value_date: yesterday, debtor: { name: "Someone else" })
    stub_booked
    stub_pending(pending, pending.deep_dup, other)
    import_and_process

    first = raw.merge(entry_reference: "reference-a")
    stub_booked(first)
    stub_pending(other)
    import_and_process

    stub_booked(first, raw.merge(entry_reference: "reference-b"))
    import_and_process

    assert_equal 3, imported_entries.count
    assert_equal 1, imported_entries.count { |entry| entry.transaction.pending? }
  end

  test "a booked twin stays visible when the cleanup had excluded its pending entry" do
    @importer.stubs(:include_pending?).returns(true)
    raw = identifierless_top_up
    stub_booked
    stub_pending(raw.merge(status: "PDNG"), raw.merge(status: "PDNG"))
    import_and_process_account
    assert_equal 2, imported_entries.count

    # One booking and one open pending of the same amount look like duplicates.
    first = raw.merge(entry_reference: "reference-a")
    stub_booked(first)
    stub_pending
    import_and_process_account
    assert_equal 1, imported_entries.to_a.count(&:auto_excluded_pending?)

    stub_booked(first, raw.merge(entry_reference: "reference-b"))
    import_and_process_account

    assert_equal [ "enable_banking_reference-a", "enable_banking_reference-b" ], imported_entries.pluck(:external_id).sort
    assert imported_entries.none? { |entry| entry.excluded? || entry.transaction.pending? }
  end

  test "a pending twin that books first claims its own entry" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"), late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)

    stub_booked(late.merge(entry_reference: "late-reference"))
    stub_pending(early.merge(status: "PDNG"))
    import_and_process

    assert_equal "enable_banking_late-reference", late_entry.reload.external_id
    assert_not late_entry.transaction.pending?
    assert early_entry.reload.transaction.pending?
    assert_equal 2, imported_entries.count
  end

  test "pending twins that book together claim their own entries in any response order" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"), late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)

    stub_booked(late.merge(entry_reference: "late-reference"), early.merge(entry_reference: "early-reference"))
    stub_pending
    import_and_process

    assert_equal "enable_banking_early-reference", early_entry.reload.external_id
    assert_equal "enable_banking_late-reference", late_entry.reload.external_id
    assert_equal 2, imported_entries.count
  end

  test "a different booking does not settle into a pending entry the user excluded" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"))
    import_and_process
    excluded = imported_entries.sole
    excluded.update!(excluded: true)

    stub_booked(late.merge(transaction_id: "late-transaction"))
    import_and_process

    assert excluded.reload.excluded?
    assert excluded.transaction.pending?
    assert_not imported_entries.find_by!(external_id: "enable_banking_late-transaction").excluded?
  end

  test "the booking of a pending entry the user excluded stays excluded" do
    @importer.stubs(:include_pending?).returns(true)
    early, _late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"))
    import_and_process
    imported_entries.sole.update!(excluded: true)

    stub_booked(early.merge(transaction_id: "early-transaction"))
    stub_pending
    import_and_process

    assert_equal "enable_banking_early-transaction", imported_entries.sole.external_id
    assert imported_entries.sole.excluded?
  end

  test "drops the matching copy, not its twin, when only one pending twin is in both endpoints" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins.map { |row| row.merge(status: "PDNG") }
    stub_booked(early)
    stub_pending(late, early.deep_dup)

    import_and_process

    assert_equal [ early[:transaction_date], late[:transaction_date] ],
      @provider_account.reload.raw_transactions_payload.map { |tx| tx["transaction_date"] }.sort
    assert_equal 2, imported_entries.count
  end

  test "a new twin that sorts first does not take the stored row's entry" do
    early, late = timed_twins
    stub_booked(late)
    import_and_process
    late_entry = imported_entries.sole
    late_entry.update!(notes: "Late movement")
    late_entry.mark_user_modified!

    stub_booked(early, late)
    import_and_process

    assert_equal 2, imported_entries.count
    assert_equal late_entry.id, entry_at(late).id
    assert_not_equal late_entry.id, entry_at(early).id
  end

  test "twins keep their entries when one is missing from a response" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"), late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)

    stub_pending(late.merge(status: "PDNG"))
    import_and_process
    assert_equal [ early_entry.id, late_entry.id ], [ entry_at(early).id, entry_at(late).id ]

    stub_pending
    stub_booked(early.merge(entry_reference: "early-reference"), late.merge(entry_reference: "late-reference"))
    import_and_process

    assert_equal "enable_banking_early-reference", early_entry.reload.external_id
    assert_equal "enable_banking_late-reference", late_entry.reload.external_id
  end

  test "a pending twin that books without an identifier settles its own entry" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"), late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)

    stub_booked(late)
    stub_pending
    import_and_process

    assert_not late_entry.reload.transaction.pending?
    assert early_entry.reload.transaction.pending?
    assert_equal 2, imported_entries.count
  end

  test "a booking settles its pending twin instead of renaming an earlier booked one" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked(early)
    import_and_process
    stub_booked(early, late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)
    assert late_entry.transaction.pending?
    early_id = early_entry.external_id

    stub_booked(late.merge(entry_reference: "late-reference"))
    import_and_process

    assert_equal early_id, early_entry.reload.external_id
    assert_equal "enable_banking_late-reference", late_entry.reload.external_id
    assert_not late_entry.transaction.pending?
    assert_equal early_entry.id, entry_at(early).id
    assert_equal 2, imported_entries.count
  end

  test "a booked twin without an identifier leaves the earlier booked row stored" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked(early)
    import_and_process
    stub_booked(early, late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)

    stub_booked(late)
    import_and_process

    assert_equal [ early_entry.id, late_entry.id ], [ entry_at(early).id, entry_at(late).id ]
    assert imported_entries.none? { |entry| entry.transaction.pending? }
    assert_equal 2, imported_entries.count
  end

  test "a settled pending row does not keep a re-issued booking from its entry" do
    @importer.stubs(:include_pending?).returns(true)
    early, _late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"))
    import_and_process
    stub_booked(early.merge(transaction_id: "first-id", note: "Settled"))
    stub_pending
    import_and_process
    entry = imported_entries.sole

    stub_booked(early.merge(transaction_id: "second-id"))
    import_and_process

    assert_equal entry.id, imported_entries.sole.id
    assert_equal "enable_banking_second-id", entry.reload.external_id
  end

  test "a booked row without an identifier leaves its pending twin's entry alone" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(late.merge(status: "PDNG"))
    import_and_process
    late_entry = imported_entries.sole

    stub_booked(early, late.merge(status: "PDNG"))
    stub_pending
    import_and_process
    assert_equal 2, imported_entries.count
    assert late_entry.reload.transaction.pending?

    stub_booked(early, late)
    import_and_process
    assert_equal 2, imported_entries.count
    assert_equal late_entry.id, entry_at(late).id
    assert imported_entries.none? { |entry| entry.transaction.pending? }
  end

  test "a new pending payment does not take over an excluded one that settles with it" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"))
    import_and_process
    imported_entries.sole.update!(excluded: true)

    settled = early.merge(transaction_id: "early-transaction")
    stub_booked(settled)
    stub_pending(late.merge(status: "PDNG"))
    import_and_process
    stub_booked(settled, late.merge(transaction_id: "late-transaction"))
    stub_pending
    import_and_process

    assert imported_entries.find_by!(external_id: "enable_banking_early-transaction").excluded?
    assert_not imported_entries.find_by!(external_id: "enable_banking_late-transaction").excluded?
    assert_equal 2, imported_entries.count
  end

  test "a new booking is not taken for a pending one that settled earlier" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"))
    import_and_process
    settled = early.merge(transaction_id: "early-transaction", note: "Settled")
    stub_booked(settled)
    stub_pending
    import_and_process
    assert_equal 1, imported_entries.count

    stub_booked(settled, late)
    import_and_process

    assert_equal 2, imported_entries.count
    assert imported_entries.none? { |entry| entry.transaction.pending? }
  end

  test "a booking refused by an excluded pending twin leaves the earlier booked twin alone" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked(early, late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)
    late_entry.update!(excluded: true)

    stub_booked(early, late.merge(transaction_id: "late-transaction", note: "Settled"))
    import_and_process

    assert_equal early_entry.id, entry_at(early).id
    assert_not early_entry.reload.excluded?
    assert late_entry.reload.excluded?
    assert_not imported_entries.find_by!(external_id: "enable_banking_late-transaction").excluded?
    assert_equal 3, imported_entries.count
  end

  test "a changed booking settles the pending twin the cleanup had excluded" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked(early, late.merge(status: "PDNG"))
    import_and_process
    early_entry, late_entry = entry_at(early), entry_at(late)
    assert late_entry.exclude_reconciled_pending!

    stub_booked(early, late.merge(transaction_id: "late-transaction", note: "Settled"))
    import_and_process

    assert_equal early_entry.id, entry_at(early).id
    assert_equal "enable_banking_late-transaction", late_entry.reload.external_id
    assert_not late_entry.excluded?
    assert_equal 2, imported_entries.count
  end

  test "counts a stored pending payment in the balance when its twin books" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins.map { |row| row.merge(credit_debit_indicator: "DBIT") }
    stub_available_balance("100.00")
    stub_booked(late.merge(status: "PDNG"))
    import_and_process

    stub_booked(early, late.merge(status: "PDNG"))
    import_and_process

    assert_equal BigDecimal("300.00"), @provider_account.reload.current_balance
  end

  test "a pending row stored by a sync that failed to process is not imported twice" do
    @importer.stubs(:include_pending?).returns(true)
    early, _late = timed_twins
    stub_booked
    stub_pending(early.merge(status: "PDNG"))
    assert @importer.import[:success]
    assert_equal 0, imported_entries.count

    stub_pending(early.merge(status: "PDNG", note: "Changed"))
    import_and_process

    assert_equal 1, imported_entries.count
  end

  test "a booking leaves the earlier booked twin alone when its pending row failed to import" do
    @importer.stubs(:include_pending?).returns(true)
    early, late = timed_twins
    stub_booked(early)
    import_and_process
    early_entry = entry_at(early)
    early_id = early_entry.external_id

    stub_booked(early, late.merge(status: "PDNG"))
    assert @importer.import[:success]
    assert_equal 1, imported_entries.count

    stub_booked(early, late.merge(transaction_id: "late-transaction"))
    import_and_process

    assert_equal early_id, early_entry.reload.external_id
    assert_equal [ early_id, "enable_banking_late-transaction" ].sort, imported_entries.pluck(:external_id).sort
    assert imported_entries.none? { |entry| entry.transaction.pending? }
  end

  test "one booking uses up one of two identical pending rows" do
    @importer.stubs(:include_pending?).returns(true)
    raw = identifierless_top_up
    stub_booked
    stub_pending(raw.merge(status: "PDNG"), raw.merge(status: "PDNG"))
    import_and_process

    stub_booked(raw.merge(transaction_id: "first-transaction"))
    [ "Changed", "Changed again" ].each do |note|
      stub_pending(raw.merge(status: "PDNG", note: note))
      import_and_process

      assert_equal 2, imported_entries.count
      assert_equal 1, imported_entries.count { |entry| entry.transaction.pending? }
    end
  end

  test "keeps identical pending payments apart when both endpoints return them" do
    @importer.stubs(:include_pending?).returns(true)
    pending = identifierless_top_up.merge(status: "PDNG")
    stub_booked(pending, pending.deep_dup)
    stub_pending(pending.deep_dup, pending.deep_dup)

    import_and_process

    assert_equal 2, imported_entries.count
  end

  test "counts an identifierless pending payment returned by both endpoints once" do
    @importer.stubs(:include_pending?).returns(true)
    pending = identifierless_top_up.merge(status: "PDNG", credit_debit_indicator: "DBIT")
    stub_booked(pending)
    stub_pending(pending.deep_dup)
    stub_available_balance("100.00")

    import_and_process

    assert_equal 1, imported_entries.count
    assert imported_entries.sole.transaction.pending?
    assert_equal BigDecimal("300.00"), @provider_account.reload.current_balance
    assert_equal [ 0 ], @provider_account.reload.raw_transactions_payload.map { |tx| tx["_content_occurrence"] }
  end

  private
    def identifierless_top_up
      {
        booking_date: Date.current.to_s,
        value_date: Date.current.to_s,
        transaction_amount: { amount: "200.00", currency: "EUR" },
        credit_debit_indicator: "CRDT",
        debtor: { name: "Own account" },
        remittance_information: [ "Apple Pay top-up" ],
        status: "BOOK"
      }
    end

    def timed_twins
      [ "12:32:00", "17:40:00" ].map { |time| identifierless_top_up.merge(transaction_date: "#{Date.current}T#{time}Z") }
    end

    # The entry imported for the stored row with this transaction_date.
    def entry_at(row)
      stored = @provider_account.reload.raw_transactions_payload.find { |tx| tx["transaction_date"] == row[:transaction_date] }
      imported_entries.find_by!(external_id: EnableBankingEntry::Processor.compute_external_id(stored))
    end

    def stub_booked(*rows)
      @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "BOOK")).returns(transactions: rows)
    end

    def stub_pending(*rows)
      @provider.stubs(:get_account_transactions).with(has_entries(transaction_status: "PDNG")).returns(transactions: rows)
    end

    def stub_available_balance(amount)
      @provider.stubs(:get_account_balances).returns(
        balances: [ { balance_type: "ITAV", balance_amount: { amount: amount, currency: "EUR" } } ]
      )
    end

    def import_and_process
      result = @importer.import
      assert result[:success], result.inspect
      processing = EnableBankingAccount::Transactions::Processor.new(@provider_account.reload).process
      assert processing[:success], processing.inspect
    end

    # The whole account run, including the pending cleanup after the import.
    def import_and_process_account
      result = @importer.import
      assert result[:success], result.inspect
      assert EnableBankingAccount::Processor.new(@provider_account.reload).process
    end

    def imported_entries
      @account.entries.where(source: "enable_banking", entryable_type: "Transaction")
    end
end
