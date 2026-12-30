# frozen_string_literal: true

require "test_helper"

class OpenfeedAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  setup do
    @openfeed_account = openfeed_accounts(:everyday)
    @account = accounts(:depository)
    @family = openfeed_items(:one).family
    AccountProvider.create!(account: @account, provider: @openfeed_account)
  end

  test "money out is stored as a positive amount" do
    process(row("out", "amount" => "-12.50"), row("in", "amount" => "25.00"))

    assert_equal BigDecimal("12.5"), entry("out").amount
    assert_equal(-25, entry("in").amount)
  end

  test "stores a transaction in its own currency, or the openfeed account's when it names none" do
    @openfeed_account.update!(currency: "NZD", current_balance: nil)
    assert_equal "USD", @account.currency

    process(row("named", "currency" => "aud"), row("unnamed"), row("unknown", "currency" => "XXX"))

    assert_equal %w[AUD NZD NZD], %w[named unnamed unknown].map { |id| entry(id).currency }
  end

  test "imports a pending transaction with a pending flag" do
    @family.update!(timezone: "Australia/Sydney")

    result = process(undated_row("t1", "status" => "PENDING", "amount" => "-12.50", "executionDateTime" => "2026-03-10T20:30:00Z"))

    assert_equal 1, result[:imported]
    assert entry("t1").transaction.pending?
    assert_equal [ BigDecimal("12.5"), Date.new(2026, 3, 11) ], [ entry("t1").amount, entry("t1").date ]
  end

  test "a pending that posts under the same id is kept as the posted entry" do
    process(row("t1", "status" => "PENDING"))
    pending = entry("t1")
    assert pending.transaction.pending?

    assert_equal 0, process(row("t1"))[:pruned_pending]

    assert_equal [ pending ], openfeed_entries
    assert_not entry("t1").transaction.pending?
  end

  test "a categorized pending transaction keeps its category when it posts" do
    category = @family.categories.create!(name: "Coffee runs")
    process(row("same", "status" => "PENDING"), row("old", "status" => "PENDING", "amount" => "-20.00"))
    [ entry("same"), entry("old") ].each do |pending|
      pending.transaction.update!(category: category)
      pending.mark_user_modified!
    end

    assert_no_difference -> { @account.entries.count } do
      process(row("same"), row("new", "amount" => "-20.00"))
    end

    [ entry("same"), entry("new") ].each do |posted|
      assert_equal category, posted.transaction.category
      assert_not posted.transaction.pending?
    end
  end

  test "a posted transaction under a new id takes over its pending entry and nothing is deleted" do
    process(row("p", "status" => "PENDING"))
    pending = entry("p")

    assert_equal 0, process(row("q", "transactionDate" => "2026-03-12"))[:pruned_pending]

    assert_equal [ pending ], openfeed_entries
    assert_equal pending, entry("q")
    assert_not entry("q").transaction.pending?
  end

  test "a pending listed before another posted transaction of the same amount is kept" do
    process(row("p", "status" => "PENDING"), row("q", "transactionDate" => "2026-03-10"))

    assert_equal %w[openfeed_p openfeed_q], openfeed_entries.map(&:external_id).sort
    assert entry("p").transaction.pending?
    assert_not entry("q").transaction.pending?
  end

  test "a posted transaction for a different amount replaces the pending one" do
    process(row("p", "status" => "PENDING"))

    assert_equal 1, process(row("q", "amount" => "-12.00"))[:pruned_pending]

    assert_equal [ entry("q") ], openfeed_entries
    assert_not entry("q").transaction.pending?
  end

  test "two pendings of one amount are both resolved when they post" do
    process(row("p1", "status" => "PENDING"), row("p2", "status" => "PENDING"))

    process(row("q1"), row("q2"))

    assert_equal %w[openfeed_q1 openfeed_q2], openfeed_entries.map(&:external_id).sort
    assert_equal [ false, false ], openfeed_entries.map { |posted| posted.transaction.pending? }
  end

  test "a pending the bank stops listing is deleted" do
    process(row("p", "status" => "PENDING"), row("t1", "amount" => "-20.00"))

    assert_equal 1, process(row("t1", "amount" => "-20.00"))[:pruned_pending]

    assert_equal [ entry("t1") ], openfeed_entries
  end

  test "a released hold disappears on the next sync" do
    process(row("p", "status" => "PENDING"))
    assert entry("p")

    assert_no_difference(-> { debug_logs.count }) { process }

    assert_empty openfeed_entries
  end

  test "a released hold the user edited or excluded is kept and is no longer pending" do
    category = @family.categories.create!(name: "Coffee runs")
    process(*%w[edited excluded untouched].map { |id| row(id, "status" => "PENDING", "transactionType" => "PAYMENT") })
    entry("edited").transaction.update!(category: category)
    entry("edited").update!(notes: "with Sam", user_modified: true)
    entry("excluded").update!(excluded: true)

    assert_difference -> { debug_logs.count }, 1 do
      assert_equal 1, process[:pruned_pending]
    end

    assert_nil entry("untouched")
    assert_equal [ category, "with Sam" ], [ entry("edited").transaction.category, entry("edited").notes ]
    assert entry("excluded").excluded?
    %w[edited excluded].each { |id| assert_equal({ "transaction_type" => "PAYMENT" }, entry(id).transaction.extra["openfeed"]) }
    log = debug_logs.last
    assert_equal [ "info", 2, @openfeed_account.account_provider ], [ log.level, log.metadata["kept"], log.account_provider ]

    assert_no_difference(-> { debug_logs.count }) { process }
  end

  test "a released hold with a file or an edit made through the assistant is kept" do
    process(*%w[file note untouched].map { |id| row(id, "status" => "PENDING") })
    entry("file").transaction.attachments.attach(io: StringIO.new("receipt"), filename: "receipt.pdf", content_type: "application/pdf")
    edit = Assistant::Function::UpdateTransaction.new(users(:family_admin)).call("id" => entry("note").entryable_id, "notes" => "with Sam")
    assert edit[:success]
    assert_not entry("note").protected_from_sync?

    assert_equal 1, process[:pruned_pending]

    assert_equal %w[openfeed_file openfeed_note], openfeed_entries.map(&:external_id).sort
    assert_equal [ false, false ], openfeed_entries.map { |kept| kept.transaction.pending? }
    assert entry("file").transaction.attachments.attached?
    assert_equal "with Sam", entry("note").notes
  end

  test "a released hold the user changes as it is about to be removed is kept" do
    {
      "note" => -> { entry("note").update!(notes: "with Sam", user_modified: true) },
      "file" => -> { entry("file").transaction.attachments.attach(io: StringIO.new("receipt"), filename: "receipt.pdf", content_type: "application/pdf") }
    }.each do |id, change|
      process(row(id, "status" => "PENDING"))

      assert_difference(-> { debug_logs.count }, 1) do
        assert_equal 0, before_first_lock_or_delete(change) { process }[:pruned_pending]
      end

      assert_not entry(id).transaction.pending?
    end

    assert_equal "with Sam", entry("note").notes
    assert entry("file").transaction.attachments.attached?
  end

  test "a released hold that is deleted or posted as it is about to be removed is left alone" do
    {
      "deleted" => -> { entry("deleted").destroy! },
      "posted" => -> { entry("posted").transaction.update!(extra: {}) }
    }.each do |id, change|
      process(row(id, "status" => "PENDING"))

      assert_no_difference(-> { debug_logs.count }) do
        assert_equal 0, before_first_lock_or_delete(change) { process }[:pruned_pending]
      end
    end

    assert_equal %w[openfeed_posted], openfeed_entries.map(&:external_id)
  end

  test "removing a released hold never waits for a lock" do
    process(row("p", "status" => "PENDING"))

    assert_queries_match(/FROM "transactions".*FOR UPDATE SKIP LOCKED/, count: 1) do
      assert_queries_match(/FROM "entries".*FOR UPDATE SKIP LOCKED/, count: 1) { process }
    end

    assert_empty openfeed_entries
  end

  test "a released hold that only Sure has categorized is removed" do
    process(row("p", "status" => "PENDING"))
    entry("p").transaction.update!(category: @family.categories.create!(name: "Coffee runs"))
    entry("p").transaction.lock_attr!(:category_id)

    assert_equal 1, process[:pruned_pending]

    assert_empty openfeed_entries
  end

  test "a kept hold is pending again if the bank lists it again, and posts as the same transaction" do
    process(row("p", "status" => "PENDING"))
    kept = entry("p")
    kept.mark_user_modified!
    process
    assert_not entry("p").transaction.pending?

    process(row("p", "status" => "PENDING"))
    assert entry("p").transaction.pending?

    process(row("p"))
    assert_equal [ kept ], openfeed_entries
    assert_not entry("p").transaction.pending?
  end

  test "an edited hold with a suggested posted version stays pending and can be merged" do
    hold, posted = suggest_posted_version

    assert hold.transaction.pending?
    assert_no_difference(-> { debug_logs.count }) { process }
    assert entry("p").transaction.pending?

    assert entry("p").transaction.merge_with_duplicate!
    assert_equal [ posted ], openfeed_entries
    assert_equal "with Sam", posted.reload.notes
  end

  test "an edited hold stops being pending once its suggestion is dismissed or the posted version is gone" do
    [ ->(hold, _) { hold.transaction.dismiss_duplicate_suggestion! }, ->(_, posted) { posted.destroy! } ].each do |settle|
      hold, posted = suggest_posted_version
      settle.call(hold, posted)

      assert_difference(-> { debug_logs.count }, 1) { process }

      assert_not hold.reload.transaction.pending?
      openfeed_entries.each(&:destroy!)
    end
  end

  test "a released hold leaves a transaction the user entered by hand" do
    by_hand = [ Time.utc(2026, 3, 9, 12), Time.utc(2026, 3, 1) ].map { |created_at| enter_by_hand(created_at: created_at) }

    assert_no_changes -> { by_hand.map { |entered| [ entered.reload.attributes, entered.transaction.attributes ] } } do
      process(row("p", "status" => "PENDING"))
      assert entry("p").transaction.pending?

      assert_equal 1, process[:pruned_pending]
    end

    assert_empty openfeed_entries
  end

  test "a transaction the user entered by hand is claimed once the hold posts under a new id" do
    entered = enter_by_hand(created_at: Time.utc(2026, 3, 9, 12))
    process(row("p", "status" => "PENDING"))

    assert_equal 1, process(row("q"))[:pruned_pending]

    assert_equal [ entered ], openfeed_entries
    assert_equal entered, entry("q")
  end

  test "a hold that posts under the same id stays beside a transaction the user entered by hand" do
    entered = enter_by_hand(created_at: Time.utc(2026, 3, 9, 12))
    process(row("p", "status" => "PENDING"))

    assert_no_changes -> { [ entered.reload.attributes, entered.transaction.attributes ] } do
      assert_equal 0, process(row("p"))[:pruned_pending]
    end

    assert_equal [ entry("p") ], openfeed_entries
    assert_not_equal entered, entry("p")
    assert_not entry("p").transaction.pending?
  end

  test "an excluded pending that posts under the same id stays excluded and is no longer pending" do
    process(row("t1", "status" => "PENDING", "transactionType" => "PAYMENT"))
    excluded = entry("t1")
    excluded.update!(excluded: true)

    2.times do
      assert_equal 0, process(row("t1", "transactionType" => "PAYMENT"))[:pruned_pending]

      assert_equal [ excluded ], openfeed_entries
      assert entry("t1").excluded?
      assert_equal({ "transaction_type" => "PAYMENT" }, entry("t1").transaction.extra["openfeed"])
    end
  end

  test "an exchange rate saved as an excluded pending posts under the same id is kept" do
    process(row("t1", "status" => "PENDING"))
    entry("t1").update!(excluded: true)

    before_first_lock_or_delete(-> { entry("t1").transaction.update!(exchange_rate: 1.5) }) { process(row("t1")) }

    assert_equal 1.5, entry("t1").transaction.exchange_rate
    assert_not entry("t1").transaction.pending?
  end

  test "an excluded pending that was locked when it posted is settled by the next sync" do
    process(row("t1", "status" => "PENDING", "transactionDate" => "2026-03-01"))
    entry("t1").update!(excluded: true)

    Transaction.stubs(:lock).returns(Transaction.none)
    process(row("t1", "transactionDate" => "2026-03-01"), row("newer", "transactionDate" => "2026-03-20"))
    assert entry("t1").transaction.pending?
    assert_equal %w[newer], stored_ids

    Transaction.unstub(:lock)
    process(row("newer", "transactionDate" => "2026-03-20"))
    assert entry("t1").excluded?
    assert_not entry("t1").transaction.pending?
  end

  test "a pending is kept while its posted version fails to import, and resolved once it succeeds" do
    category = @family.categories.create!(name: "Coffee runs")
    process(row("p", "status" => "PENDING"))
    pending = entry("p")
    pending.transaction.update!(category: category)
    taken = @account.entries.create!(name: "Taken", date: Date.new(2026, 3, 1), amount: 1, currency: "AUD",
                                     source: "openfeed", external_id: "openfeed_q", entryable: Valuation.new(kind: "reconciliation"))

    result = process(row("q"))
    assert_equal [ 1, 0 ], result.values_at(:failed, :pruned_pending)
    assert entry("p").transaction.pending?

    taken.destroy!
    process(row("q"))

    assert_equal [ pending ], openfeed_entries
    assert_equal category, entry("q").transaction.category
    assert_not entry("q").transaction.pending?
  end

  test "pending entries are kept while nothing has been fetched" do
    process(row("p", "status" => "PENDING"))
    @openfeed_account.update!(raw_transactions_payload: nil)

    assert_equal 0, OpenfeedAccount::Transactions::Processor.new(@openfeed_account).process[:pruned_pending]

    assert entry("p").transaction.pending?
  end

  test "another provider's pending entries on the same account are left alone" do
    other = @account.entries.create!(name: "Hold", date: Date.new(2026, 3, 9), amount: 10, currency: "USD", source: "up",
                                     external_id: "up_p", entryable: Transaction.new(extra: { "up" => { "pending" => true } }))
    process(row("p", "status" => "PENDING"))

    process

    assert_equal [ other ], @account.entries.where(external_id: %w[up_p openfeed_p]).to_a
  end

  test "a listed pending is kept when it fails to import" do
    process(row("p", "status" => "PENDING"))
    Account::ProviderImportAdapter.any_instance.stubs(:import_transaction).raises(StandardError, "boom")

    assert_not process(row("p", "status" => "PENDING"))[:success]

    assert entry("p")
  end

  test "a pending still listed is kept" do
    process(row("t1", "status" => "PENDING"))

    travel 1.hour do
      assert_no_changes -> { [ entry("t1").updated_at, entry("t1").transaction.updated_at ] } do
        process(row("t1", "status" => "PENDING"))
      end
    end

    assert entry("t1").transaction.pending?
  end

  test "treats a transaction with no status as posted" do
    result = process(row("t1").except("status"))

    assert entry("t1")
    assert_equal 1, result[:imported]
  end

  test "dates a transaction by the family's calendar" do
    @family.update!(timezone: "Pacific/Auckland")

    process(undated_row("t1", "executionDateTime" => "2026-03-10T12:00:00Z"))

    assert_equal Date.new(2026, 3, 11), entry("t1").date
  end

  test "skips a transaction with no usable date" do
    result = nil
    assert_difference -> { debug_logs.count }, 1 do
      result = process(undated_row("t1"), undated_row("t2", "postedDateTime" => "not a date"))
    end

    assert_nil entry("t1")
    assert_nil entry("t2")
    assert_equal 2, result[:skipped]
    assert_equal 2, debug_logs.last.metadata["skipped"]
  end

  test "names a transaction by merchant and description" do
    process(
      row("both", "merchantName" => "Woolworths", "description" => "WOOLWORTHS 1234 SYDNEY"),
      row("equal", "merchantName" => "Woolworths", "description" => "Woolworths"),
      row("merchant", "merchantName" => "Woolworths", "description" => ""),
      row("description", "description" => "WOOLWORTHS 1234 SYDNEY"),
      row("type", "transactionType" => "PAYMENT"),
      row("nothing")
    )

    assert_equal "Woolworths - WOOLWORTHS 1234 SYDNEY", entry("both").name
    assert_equal "Woolworths", entry("equal").name
    assert_equal "Woolworths", entry("merchant").name
    assert_equal "WOOLWORTHS 1234 SYDNEY", entry("description").name
    assert_equal "PAYMENT", entry("type").name
    assert_equal I18n.t("transactions.unknown_name"), entry("nothing").name
  end

  test "limits a long name to 255 characters" do
    process(row("t1", "description" => "x" * 300))

    assert_equal 255, entry("t1").name.length
  end

  test "records the merchant" do
    process(row("t1", "merchantName" => "Woolworths"), row("t2", "merchantName" => "WOOLWORTHS"))

    merchant = entry("t1").transaction.merchant
    assert_equal "Woolworths", merchant.name
    assert_equal "openfeed", merchant.source
    assert_equal merchant, entry("t2").transaction.merchant
  end

  test "a merchant that cannot be stored does not stop its transaction" do
    Account::ProviderImportAdapter.any_instance.stubs(:find_or_create_merchant).raises(ActiveRecord::RecordInvalid)

    assert_difference -> { debug_logs.where(level: "warn").count }, 1 do
      assert process(row("t1", "merchantName" => "Woolworths"))[:success]
    end

    assert_equal "Woolworths", entry("t1").name
    assert_nil entry("t1").transaction.merchant

    log = debug_logs.last
    assert_equal @openfeed_account.account_provider, log.account_provider
    assert_equal [ "t1", "ActiveRecord::RecordInvalid" ], log.metadata.values_at("transaction_id", "error_class")
    assert_predicate log.metadata["error"], :present?
    assert_no_match(/Woolworths/, log.attributes.to_s)
  end

  test "keeps openfeed's own fields beside the transaction" do
    process(row("t1", "transactionType" => "PAYMENT", "merchantCategoryCode" => "5411", "reference" => "ref", "billerCode" => ""))

    assert_equal({ "transaction_type" => "PAYMENT", "merchant_category_code" => "5411", "reference" => "ref" },
                 entry("t1").transaction.extra["openfeed"])
    assert_equal "ref", entry("t1").notes
  end

  test "keeps the biller's details beside the transaction" do
    process(row("t1", "billerCode" => "12345", "billerName" => "Power Co", "apcaNumber" => "000001"))

    assert_equal({ "biller_code" => "12345", "biller_name" => "Power Co", "apca_number" => "000001" },
                 entry("t1").transaction.extra["openfeed"])
  end

  test "importing the same transaction twice changes nothing" do
    process(row("t1", "merchantName" => "Woolworths", "reference" => "ref"))

    travel 1.hour do
      assert_no_difference -> { @account.entries.count } do
        assert_no_changes -> { [ entry("t1").updated_at, entry("t1").transaction.updated_at ] } do
          process(row("t1", "merchantName" => "Woolworths", "reference" => "ref"))
        end
      end
    end
  end

  test "skips a transaction without an amount" do
    result = process(row("t1").except("amount"), row("t2", "amount" => "abc"))

    assert_nil entry("t1")
    assert_nil entry("t2")
    assert_equal 2, result[:skipped]
  end

  test "skips a transaction without an id" do
    assert_equal 1, process(row(nil))[:skipped]
  end

  test "an account without stored transactions has nothing to import" do
    assert_no_difference -> { debug_logs.count } do
      assert_equal({ success: true, total: 0, imported: 0, skipped: 0, failed: 0, pruned_pending: 0, errors: [] },
                   OpenfeedAccount::Transactions::Processor.new(@openfeed_account).process)
    end
  end

  test "drops stored rows older than the overlap once they are imported" do
    process(*rows_by_age(30, 3, 0))

    assert_equal %w[age3 age0], stored_ids
    assert entry("age30")
    assert entry("age3")
    assert entry("age0")
  end

  test "keeps a row dated exactly at the overlap" do
    process(*rows_by_age(8, 7, 0))

    assert_equal %w[age7 age0], stored_ids
  end

  test "keeps every stored row when one fails to import" do
    rows = rows_by_age(30, 3, 0)
    @account.entries.create!(name: "Taken", date: Date.new(2026, 3, 1), amount: 1, currency: "AUD",
                             source: "openfeed", external_id: "openfeed_age3", entryable: Valuation.new(kind: "reconciliation"))

    result = nil
    assert_difference -> { debug_logs.where(level: "warn").count }, 1 do
      result = process(*rows)
    end

    assert_equal 1, result[:failed]
    assert_equal 2, result[:imported]
    assert_not result[:success]
    assert_equal rows, @openfeed_account.reload.raw_transactions_payload
  end

  test "never drops a row it cannot date" do
    process(undated_row("undated"), *rows_by_age(30, 0))

    assert_equal %w[undated age0], stored_ids
  end

  test "a new pending does not trim older posted rows" do
    pending = row("p", "status" => "PENDING", "transactionDate" => "2026-03-31")

    process(*rows_by_age(25, 20), pending)

    assert_equal %w[age25 age20 p], stored_ids
  end

  test "a pending older than the overlap stays stored after trimming" do
    process(*rows_by_age(30, 0), row("p", "status" => "PENDING", "transactionDate" => "2026-03-01"))

    assert_equal %w[age0 p], stored_ids
    assert entry("p").transaction.pending?
  end

  test "importing again after trimming changes nothing" do
    process(*rows_by_age(30, 3, 0))

    assert_no_difference -> { @account.entries.count } do
      assert_no_changes -> { @openfeed_account.reload.attributes.slice("raw_transactions_payload", "updated_at") } do
        OpenfeedAccount::Transactions::Processor.new(@openfeed_account).process
      end
    end
  end

  private

    def process(*rows)
      @openfeed_account.update!(raw_transactions_payload: rows)
      OpenfeedAccount::Transactions::Processor.new(@openfeed_account).process
    end

    # Makes a change after the entries to remove are read, and before the first one is locked or deleted
    def before_first_lock_or_delete(change, &block)
      subscriber = Object.new
      subscriber.define_singleton_method(:start) do |_name, _id, payload|
        next unless change && payload[:sql].match?(/\ADELETE|FOR UPDATE/)

        pending_change, change = change, nil
        pending_change.call
      end
      subscriber.define_singleton_method(:finish) { |*| }

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record", &block).tap { assert_nil change }
    end

    def row(id, attributes = {})
      undated_row(id, { "transactionDate" => "2026-03-09" }.merge(attributes))
    end

    def undated_row(id, attributes = {})
      { "transactionId" => id, "status" => "POSTED", "amount" => "-10.00" }.merge(attributes)
    end

    # Returns an edited hold and the posted transaction suggested for it, which came under a new id with a tip
    def suggest_posted_version
      process(row("p", "status" => "PENDING", "merchantName" => "Cafe"))
      entry("p").update!(notes: "with Sam", user_modified: true)
      process(row("q", "amount" => "-12.00", "merchantName" => "Cafe"))

      [ entry("p"), entry("q") ].tap { |hold, posted| assert_equal posted, hold.transaction.potential_duplicate_entry }
    end

    # Entered ahead of its date when created before it
    def enter_by_hand(created_at:)
      @account.entries.create!(name: "Coffee", date: Date.new(2026, 3, 9), amount: 10, currency: @openfeed_account.currency,
                               notes: "with Sam", created_at: created_at, entryable: Transaction.new)
    end

    def rows_by_age(*ages)
      ages.map { |age| row("age#{age}", "transactionDate" => (Date.new(2026, 3, 31) - age).iso8601) }
    end

    def entry(id)
      @account.entries.find_by(external_id: "openfeed_#{id}", source: "openfeed")
    end

    def openfeed_entries
      @account.entries.where(source: "openfeed").to_a
    end

    def stored_ids
      @openfeed_account.reload.raw_transactions_payload.pluck("transactionId")
    end

    def debug_logs
      DebugLogEntry.where(provider_key: "openfeed", source: "OpenfeedAccount::Transactions::Processor")
    end
end
