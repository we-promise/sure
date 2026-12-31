require "test_helper"

class AkahuAccount::ProcessorTest < ActiveSupport::TestCase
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
      name: "Test Invest - Portfolio",
      account_id: "investment_123",
      currency: "NZD",
      current_balance: 12_345.67
    )
    @account = Account.create!(
      family: @family,
      name: "Portfolio",
      accountable: Investment.new,
      balance: 0,
      cash_balance: 999,
      currency: "NZD"
    )

    AccountProvider.create!(account: @account, provider: @akahu_account)
  end

  test "updates investment account balance without treating portfolio value as cash" do
    AkahuAccount::Processor.new(@akahu_account).process

    @account.reload
    assert_equal BigDecimal("12345.67"), @account.balance
    assert_equal BigDecimal("0"), @account.cash_balance
    assert_equal "NZD", @account.currency
  end

  test "transaction processor prunes malformed pending rows but keeps false and current rows" do
    malformed = create_pending_entry("akahu_malformed", "maybe")
    false_flag = create_pending_entry("akahu_false", "off")
    current = create_pending_entry("akahu_current", "maybe")

    pruned = AkahuAccount::Transactions::Processor.new(@akahu_account)
      .send(:prune_stale_pending_entries, [ current.external_id ])

    assert_equal 1, pruned
    assert_not Entry.exists?(malformed.id)
    assert Entry.exists?(false_flag.id)
    assert Entry.exists?(current.id)
  end

  test "keeps one entry when a pending charge stays listed beside its booked copy" do
    charge = { "date" => Date.current.iso8601, "amount" => -5, "description" => "Coffee" }

    [ { "_id" => "hold" }, {} ].each do |pending_id|
      pending = charge.merge("_pending" => true).merge(pending_id)
      booked = charge.merge("_id" => "booked")

      [ [ pending, booked ], [ booked, pending ] ].each do |rows|
        @account.entries.reload.destroy_all
        process_transactions([ pending ])
        3.times do
          process_transactions(rows)
          assert_equal [ "akahu_booked" ], external_ids
        end
      end
    end
  end

  test "keeps one entry when only the booked copy names the merchant" do
    pending = { "date" => Date.current.iso8601, "amount" => -5, "description" => "COFFEE PONSONBY", "_pending" => true }
    booked = pending.merge("_id" => "booked", "_pending" => false, "merchant" => { "_id" => "m1", "name" => "Coffee Shop" })

    process_transactions([ pending ])
    3.times do
      process_transactions([ booked, pending ])
      assert_equal [ "akahu_booked" ], external_ids
    end
  end

  test "a booking that takes another charge's pending row leaves the others alone" do
    category = @family.categories.create!(name: "Eating out")

    # A pending row for the same store as the booking is listed too, but not counted.
    [ [ "Fuel", "Cafe", %w[akahu_a akahu_b akahu_c] ], [ "Store", "Cafe", %w[akahu_b akahu_c] ], [ "Store", "Store", %w[akahu_b akahu_c] ] ].each do |first, third, counted|
      @account.entries.reload.destroy_all
      store, booked, pending = charge("a", "Store", true), charge("b", first, false), charge("c", third, true)

      process_transactions([ store ])
      2.times { process_transactions([ booked, store, pending ]) }
      assert_equal counted, external_ids
      entry = @account.entries.find_by!(external_id: "akahu_c")
      entry.transaction.update!(category: category)

      3.times do
        process_transactions([ booked, charge("a2", "Store", false), pending ])
        assert_equal %w[akahu_a2 akahu_b akahu_c], external_ids
        assert_equal [ "akahu_c", third, category ], [ entry.reload.external_id, entry.name, entry.transaction.category ]
        assert entry.transaction.pending?
      end

      process_transactions([ booked, charge("a2", "Store", false), charge("c2", third, false) ])
      assert_equal %w[akahu_a2 akahu_b akahu_c2], external_ids
      assert_equal [ "akahu_c2", category ], [ entry.reload.external_id, entry.transaction.category ]
    end
  end

  test "a pending row whose amount changes counts as its own charge and leaves another charge's entry alone" do
    category = @family.categories.create!(name: "Eating out")
    store, booked, cafe = charge("a", "Store", true), charge("b", "Store", false), charge("c", "Cafe", true)
    revised = store.merge("amount" => -7)

    # Changed the first time it is listed again, or later.
    [ 0, 2 ].each do |syncs|
      @account.entries.reload.destroy_all
      process_transactions([ store ])
      process_transactions([ booked ])
      syncs.times { process_transactions([ booked, store ]) }
      process_transactions([ booked, revised, cafe ])
      entry = @account.entries.find_by!(external_id: "akahu_c")
      entry.transaction.update!(category: category)

      3.times do
        process_transactions([ booked, revised, charge("c2", "Cafe Ltd", false) ])
        assert_equal({ "akahu_a" => 7, "akahu_b" => 5, "akahu_c2" => 5 }, @account.entries.where(excluded: false).pluck(:external_id, :amount).to_h)
        assert_equal [ "akahu_c2", category ], [ entry.reload.external_id, entry.transaction.category ]
      end
    end
  end

  test "a settled pending row stops counting once Akahu no longer lists it" do
    booked = charge("b", "Store", false)
    process_transactions([ charge("a", "Store", true) ])
    2.times { process_transactions([ booked, charge("a", "Store", true) ]) }
    assert @account.entries.find_by!(external_id: "akahu_a").excluded?

    process_transactions([ booked ])
    assert_not @account.entries.exists?(external_id: "akahu_a")

    process_transactions([ booked, charge("c", "Cafe", true) ])
    entry = @account.entries.find_by!(external_id: "akahu_c")
    process_transactions([ booked, charge("c2", "Cafe Ltd", false) ])
    assert_equal %w[akahu_b akahu_c2], external_ids
    assert_equal "akahu_c2", entry.reload.external_id
  end

  test "logs account processing failures without raw exception message" do
    sensitive_message = "provider returned account holder details"
    error = RuntimeError.new(sensitive_message)

    @akahu_account.stubs(:current_account).returns(@account)
    @account.stubs(:update!).raises(error)
    scope = RecordingSentryScope.new
    Sentry.expects(:capture_exception).with do |captured_error|
      captured_error.is_a?(AkahuAccount::Processor::SanitizedProcessingError) &&
        !captured_error.equal?(error) &&
        captured_error.cause.nil? &&
        captured_error.message == "Akahu account processing failed" &&
        !captured_error.message.include?(sensitive_message)
    end.yields(scope).once
    Rails.logger.expects(:error).with do |message|
      message.include?("akahu_account_id=#{@akahu_account.id}") &&
        message.include?("error_class=RuntimeError") &&
        !message.include?(sensitive_message)
    end.once

    assert_raises(RuntimeError) do
      AkahuAccount::Processor.new(@akahu_account).process
    end

    assert_equal(
      {
        akahu_account_id: @akahu_account.id,
        context: "account",
        error_class: "RuntimeError"
      },
      scope.tags
    )
    assert_equal(
      {
        akahu_account_id: @akahu_account.id,
        context: "account",
        error_class: "RuntimeError"
      },
      scope.contexts["akahu_account_processor"]
    )
  end

  test "logs transaction processing failures without raw exception message" do
    sensitive_message = "provider returned account number 12-3456"
    error = RuntimeError.new(sensitive_message)

    AkahuAccount::Transactions::Processor.any_instance.stubs(:process).raises(error)
    scope = RecordingSentryScope.new
    Sentry.expects(:capture_exception).with do |captured_error|
      captured_error.is_a?(AkahuAccount::Processor::SanitizedProcessingError) &&
        !captured_error.equal?(error) &&
        captured_error.cause.nil? &&
        captured_error.message == "Akahu account processing failed" &&
        !captured_error.message.include?(sensitive_message)
    end.yields(scope).once
    Rails.logger.expects(:error).with do |message|
      message.include?("akahu_account_id=#{@akahu_account.id}") &&
        message.include?("error_class=RuntimeError") &&
        !message.include?(sensitive_message)
    end.once

    result = AkahuAccount::Processor.new(@akahu_account).process

    assert_equal false, result[:success]
    assert_equal(
      {
        akahu_account_id: @akahu_account.id,
        context: "transactions",
        error_class: "RuntimeError"
      },
      scope.tags
    )
    assert_equal(
      {
        akahu_account_id: @akahu_account.id,
        context: "transactions",
        error_class: "RuntimeError"
      },
      scope.contexts["akahu_account_processor"]
    )
  end

  class RecordingSentryScope
    attr_reader :tags, :contexts

    def initialize
      @tags = {}
      @contexts = {}
    end

    def set_tags(tags)
      @tags.merge!(tags)
    end

    def set_context(name, context)
      @contexts[name] = context
    end
  end

  private
    def process_transactions(rows)
      @akahu_account.update!(raw_transactions_payload: rows)
      AkahuAccount::Transactions::Processor.new(AkahuAccount.find(@akahu_account.id)).process
    end

    # What reports count.
    def external_ids = @account.entries.where(excluded: false).pluck(:external_id).sort

    def charge(id, name, pending)
      { "_id" => id, "date" => Date.current.iso8601, "amount" => -5, "description" => name, "_pending" => pending }
    end

    def create_pending_entry(external_id, pending)
      @account.entries.create!(
        name: external_id, date: 10.days.ago.to_date, amount: 10, currency: "NZD",
        source: "akahu", external_id: external_id,
        entryable: Transaction.new(extra: { "akahu" => { "pending" => pending } })
      )
    end
end
