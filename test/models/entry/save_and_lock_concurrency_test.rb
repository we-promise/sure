require "test_helper"

# Separate connections need committed records so the user edit and the sync
# can observe each other without changing fixtures shared by other tests.
class Entry::SaveAndLockConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Save and lock race", currency: "USD")
    @category = Category.create!(family: @family, name: "Provider", color: "#0d9488", lucide_icon: "tag")
    @user_category = Category.create!(family: @family, name: "User", color: "#0d9488", lucide_icon: "tag")
    @account = Account.create!(
      family: @family, name: "Checking", currency: "USD",
      balance: 0, accountable: Depository.new
    )
    @entry = Entry.create!(
      account: @account, name: "Provider name", date: Date.current,
      amount: 10, currency: "USD", external_id: "race-1", source: "simplefin",
      entryable: Transaction.new
    )
  end

  teardown do
    if @account
      entries = Entry.where(account: @account, entryable_type: "Transaction")
      transaction_ids = entries.pluck(:entryable_id)
      DataEnrichment.where(enrichable_type: "Entry", enrichable_id: entries.select(:id)).delete_all
      DataEnrichment.where(enrichable_type: "Transaction", enrichable_id: transaction_ids).delete_all
      entries.delete_all
      Transaction.where(id: transaction_ids).delete_all
    end
    Category.where(family_id: @family.id).delete_all if @family
    if @account
      Sync.where(syncable: @account).delete_all
      Account.where(id: @account.id).delete_all
      Depository.where(id: @account.accountable_id).delete_all
    end
    Rule.where(family_id: @family.id).destroy_all if @family
    Family.where(id: @family.id).delete_all if @family
  end

  test "replaying a pending payment cannot overwrite the booking that claimed it" do
    pending = { source: "plaid", external_id: "P", amount: 40, currency: "USD", date: Date.current,
                name: "Card", extra: { "plaid" => { "pending" => true } } }
    adapter = Account::ProviderImportAdapter.new(@account)
    payment = adapter.import_transaction(**pending)

    race_with_sync(sync: -> { adapter.import_transaction(**pending) }) do |wait|
      Entry.transaction do
        adapter.import_transaction(**pending.merge(external_id: "Q", pending_transaction_id: "P", amount: 45, extra: nil))
        wait.call
      end
    end

    assert_equal "Q", payment.reload.external_id
    assert_equal 45, payment.amount
    assert_not payment.transaction.pending?
    assert_not @account.entries.exists?(external_id: "P")
  end

  test "a stale explicit Plaid link cannot claim a different payment of the same amount" do
    attrs = { source: "plaid", amount: 40, currency: "USD", date: Date.current, name: "Card" }
    adapter = Account::ProviderImportAdapter.new(@account)
    pending = attrs.merge(extra: { "plaid" => { "pending" => true } })
    first = adapter.import_transaction(**pending, external_id: "A")
    second = adapter.import_transaction(**pending, external_id: "B")
    posted = attrs.merge(pending_transaction_id: "A")

    result = race_with_sync(sync: -> { adapter.import_transaction(**posted, external_id: "second-post") }) do |wait|
      Entry.transaction do
        adapter.import_transaction(**posted, external_id: "first-post")
        wait.call
      end
    end

    assert_equal "first-post", first.reload.external_id
    assert_equal "B", second.reload.external_id
    assert second.transaction.pending?
    assert_equal "second-post", result.reload.external_id
  end

  test "an unchanged Trade Republic replay takes transaction locks in bulk edit order" do
    provider = TradeRepublicAccount.new(kind: "cash", currency: "USD", trade_republic_item: TradeRepublicItem.new(family: @family))
    provider.association(:account).target = @account
    events = %w[first second].map do |id|
      { id: id, timestamp: "2026-08-01T10:00:00Z", category: "PAYMENT_RECEIVED", detail: { amount: "20.00", currency: "USD" } }
    end
    provider.raw_timeline_payload = events
    replay = -> { Entry.transaction { TradeRepublicAccount::ActivitiesProcessor.new(provider).process } }
    assert_equal 2, replay.call[:transactions]
    low, high = @account.entries.where(source: "trade_republic").reorder(:entryable_id).to_a
    provider.raw_timeline_payload = events.reverse if low.external_id == "trade_republic_event_first"

    result = race_with_sync(sync: replay) do |wait|
      Entry.transaction do
        Transaction.lock.find(low.entryable_id)
        wait.call
        # The importer must be waiting for low before it takes high.
        Entry.lock_for_bulk_update!([ low.id, high.id ])
      end
    end

    assert_equal 2, result[:transactions]
    assert_equal 0, result[:failed]
  end

  test "a provider sync waits for a user edit in progress and keeps it" do
    race_with_user_edit(
      edit: ->(entry) { entry.update(name: "User name") },
      sync: -> {
        Account::ProviderImportAdapter.new(@account).import_transaction(
          external_id: "race-1", amount: 10, currency: "USD", date: Date.current,
          name: "Renamed by provider", source: "simplefin"
        )
      },
      must_wait: true
    )

    @entry.reload
    assert_equal "User name", @entry.name
    assert @entry.locked?(:name)
    assert @entry.user_modified?
  end

  test "a rule waits for a user edit in progress and keeps its category" do
    stale_transaction = Transaction.find(@entry.entryable_id)

    race_with_user_edit(
      edit: ->(entry) { entry.update(entryable_attributes: { id: entry.entryable_id, category_id: @user_category.id }) },
      sync: -> { stale_transaction.enrich_attribute(:category_id, @category.id, source: "rule") },
      must_wait: true
    )

    transaction = @entry.reload.transaction
    assert_equal @user_category.id, transaction.category_id
    assert transaction.locked?(:category_id)
  end

  test "an edit of a tagged entry and a rule on its transaction do not deadlock" do
    tag = Tag.create!(family: @family, name: "Race")
    @entry.transaction.update!(tag_ids: [ tag.id ])
    stale_transaction = Transaction.find(@entry.entryable_id)

    # The edit writes only the entry, then locks its tags on the transaction;
    # the rule writes the transaction, then touches the entry.
    race_with_user_edit(
      edit: ->(entry) { entry.update(notes: "User note") },
      sync: -> { stale_transaction.enrich_attribute(:category_id, @category.id, source: "rule") },
      lock_tags: :if_any
    )

    @entry.reload
    assert_equal "User note", @entry.notes
    assert @entry.transaction.locked?(:tag_ids)
    assert_equal @category.id, @entry.transaction.category_id
  ensure
    Tagging.where(tag: tag).delete_all if tag
    Tag.where(id: tag.id).delete_all if tag
  end

  test "a notes-appending rule and a sync holding the transaction row do not deadlock" do
    rule = Rule.create!(
      family: @family, resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "append_transaction_notes", value: "Check receipt") ]
    )
    pool = ActiveRecord::Base.connection_pool
    observer = Entry.connection
    held = Queue.new
    release = Queue.new
    rule_pids = Queue.new
    rule_thread = nil

    # Takes the rows in the order syncs and edits do: transaction, then entry.
    holder = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET statement_timeout = '30s'")
        Entry.transaction do
          Transaction.unscoped.where(id: @entry.entryable_id).lock.pick(:id)
          held << connection.select_value("SELECT pg_backend_pid()")
          release.pop
          Entry.unscoped.where(id: @entry.id).lock.pick(:id)
        end
        true
      ensure
        connection.execute("SET statement_timeout = 0")
      end
    end
    holder.report_on_exception = false
    holder_pid = pop_with_timeout(held, holder, "holder did not lock the transaction")

    rule_thread = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET statement_timeout = '30s'")
        rule_pids << connection.select_value("SELECT pg_backend_pid()")
        rule.actions.first.apply(Transaction.where(id: @entry.entryable_id))
      ensure
        connection.execute("SET statement_timeout = 0")
      end
    end
    rule_thread.report_on_exception = false
    rule_pid = pop_with_timeout(rule_pids, rule_thread, "rule did not start")

    wait_until_blocked_or_done(observer, rule_thread, rule_pid, holder_pid)
    release << true

    assert holder.join(10), "holder did not finish"
    assert rule_thread.join(10), "rule did not finish"
    assert holder.value
    assert_equal 1, rule_thread.value
    assert_equal "Check receipt", @entry.reload.notes
  ensure
    release << true
    [ holder, rule_thread ].compact.each { |thread| thread.kill unless thread.join(5) }
  end

  private
    # Runs the user's save in one connection and pauses it before the locks are
    # written. The sync runs in another connection meanwhile; the edit
    # continues once the sync waits on it (or has finished without waiting).
    def race_with_user_edit(edit:, sync:, lock_tags: nil, must_wait: false)
      race_with_sync(sync: sync, must_wait: must_wait) do |wait|
        entry = Entry.find(@entry.id)
        entry.save_and_lock_attributes(user_modified: true, lock_tags: lock_tags) do
          edit.call(entry).tap { wait.call }
        end
      end
    end

    def race_with_sync(sync:, must_wait: true)
      pool = ActiveRecord::Base.connection_pool
      assert_operator pool.size, :>=, 3, "race regression needs user, sync and observer connections"
      observer = Entry.connection
      saved = Queue.new
      resume = Queue.new
      sync_pids = Queue.new
      sync_thread = nil

      user_thread = Thread.new do
        pool.with_connection do |connection|
          connection.execute("SET statement_timeout = '30s'")
          yield -> {
            saved << connection.select_value("SELECT pg_backend_pid()")
            resume.pop
          }
        ensure
          connection.execute("SET statement_timeout = 0")
        end
      end
      user_thread.report_on_exception = false
      user_pid = pop_with_timeout(saved, user_thread, "first transaction did not acquire its locks")

      sync_thread = Thread.new do
        pool.with_connection do |connection|
          connection.execute("SET statement_timeout = '30s'")
          sync_pids << connection.select_value("SELECT pg_backend_pid()")
          sync.call
        ensure
          connection.execute("SET statement_timeout = 0")
        end
      end
      sync_thread.report_on_exception = false
      sync_pid = pop_with_timeout(sync_pids, sync_thread, "sync did not start")

      wait_until_blocked_or_done(observer, sync_thread, sync_pid, user_pid, must_wait: must_wait)
      resume << true

      assert user_thread.join(10), "first transaction did not finish"
      assert sync_thread.join(10), "sync did not finish after the first transaction committed"
      assert user_thread.value, "first transaction did not commit"
      sync_thread.value
    ensure
      resume << true
      [ user_thread, sync_thread ].compact.each { |thread| thread.kill unless thread.join(5) }
    end

    def pop_with_timeout(queue, thread, message)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      loop do
        return queue.pop unless queue.empty?
        unless thread.alive?
          thread.value # Propagate the thread's failure instead of a timeout.
          flunk message
        end
        flunk message if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.01
      end
    end

    # must_wait: the sync has to block on the user's connection; finishing
    # first means it skipped or deferred the row instead of waiting.
    def wait_until_blocked_or_done(observer, sync_thread, sync_pid, user_pid, must_wait: false)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      loop do
        unless sync_thread.alive?
          if must_wait
            sync_thread.value # Propagate the sync's own failure first.
            flunk "sync finished without waiting on the first transaction"
          end
          return
        end

        blocked = observer.uncached do
          observer.select_value("SELECT #{Integer(user_pid)} = ANY(pg_blocking_pids(#{Integer(sync_pid)}))")
        end
        return if blocked

        flunk "sync neither finished nor waited on the first transaction" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.01
      end
    end
end
