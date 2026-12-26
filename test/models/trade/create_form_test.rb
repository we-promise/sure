require "test_helper"

class Trade::CreateFormTest < ActiveSupport::TestCase
  include GoalPledgeTestHelper

  setup do
    @account = accounts(:investment)
  end

  # Named, not anonymous: Active Job error logging demodulizes the adapter
  # class name, which is nil for a Class.new wrapper and raises a second
  # error that masks the enqueue failure.
  class FailingSettlementQueueAdapter
    def enqueue(_job)
      raise StandardError, "queue unavailable"
    end
  end

  # The API runs the form inside its own transaction, so a pledge must wait
  # for that to commit rather than resolve inside it.
  test "an unlinked deposit resolves its pledge only once the caller's transaction commits" do
    pledge = open_transfer_pledge(@account, amount: 250)

    ApplicationRecord.transaction do
      Trade::CreateForm.new(account: @account, type: "deposit", date: Date.current, amount: 250, currency: "USD").create

      assert_equal "open", pledge.reload.status
    end

    assert_equal "matched", pledge.reload.status
  end

  test "a buy that fails to save does not leave a new security behind" do
    Security.stubs(:search_provider).returns([])

    assert_no_difference [ "Security.count", "Entry.count" ] do
      entry = create_activity("buy", date: nil, qty: 1, price: 10, manual_ticker: "ORPHANTEST")

      assert_not entry.persisted?
      assert_includes entry.errors.attribute_names, :date
    end
  end

  # The API runs the form inside its own transaction, which still commits when the
  # entry does not save.
  test "a buy that fails to save inside the caller's transaction does not leave a new security behind" do
    Security.stubs(:search_provider).returns([])

    assert_no_difference "Security.count" do
      ApplicationRecord.transaction do
        assert_not create_activity("buy", date: nil, qty: 1, price: 10, manual_ticker: "ORPHANTEST").persisted?
      end
    end
  end

  test "a buy on a chosen exchange is not booked on another one when the lookup misses" do
    other = Security.create!(ticker: "ACME", exchange_operating_mic: "IEXG", country_code: "US", price_provider: "yahoo_finance")
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data", "yahoo_finance" ])
    Security.stubs(:search_provider).returns([])

    entry = create_activity("buy", date: Date.current, qty: 1, price: 10, ticker: "ACME|XNAS|twelve_data")

    assert entry.persisted?
    assert_equal "XNAS", entry.trade.security.exchange_operating_mic
    assert_equal "yahoo_finance", other.reload.price_provider
  end

  test "a buy that saves keeps the security it resolved" do
    Security.stubs(:search_provider).returns([])

    assert_difference [ "Security.count", "Entry.count" ], 1 do
      entry = create_activity("buy", date: Date.current, qty: 1, price: 10, manual_ticker: "ORPHANTEST")

      assert entry.persisted?
      assert_equal Security.find_by!(ticker: "ORPHANTEST"), entry.trade.security
    end
  end

  # "|XNYS" is present as a combobox value but parses to a blank ticker, so
  # resolution returns nil security instead of raising.
  test "interest and fee with a malformed ticker return a security-required error without saving" do
    %w[interest fee].each do |type|
      assert_no_difference [ "Security.count", "Entry.count" ], type do
        entry = create_activity(type, date: Date.current, amount: 5, ticker: "|XNYS")

        assert_not entry.persisted?, type
        assert_includes entry.errors.attribute_names, :base, type
        assert_includes entry.errors[:base], I18n.t("trades.form.security_required"), type
      end
    end
  end

  # Locks in the dividend error for a malformed ticker: previously this came
  # back via NoMethodError + rescue; now the explicit nil guard returns it
  # (the interest/fee tests above are the RED evidence for that guard).
  test "dividend with a malformed ticker returns the dividend security-required error without saving" do
    assert_no_difference [ "Security.count", "Entry.count" ] do
      entry = create_activity("dividend", date: Date.current, amount: 5, ticker: "|XNYS")

      assert_not entry.persisted?
      assert_includes entry.errors.attribute_names, :base
      assert_includes entry.errors[:base], I18n.t("trades.form.dividend_requires_security")
    end
  end

  # Pin test for the inner rescue in create_dividend_income: a resolution
  # failure becomes nil, the explicit guard returns the
  # dividend_requires_security error entry, and nothing is saved. This also
  # passed under the old broad rescue, so it does not verify the rescue
  # narrowing — the deferred settlement-enqueue test below covers that.
  # It does pin the inner branch's existence: without that rescue, the
  # StandardError would propagate out of create instead of returning the
  # error entry, failing this test.
  test "a dividend whose security resolution raises returns the dividend security-required error without saving" do
    Security::Resolver.any_instance.stubs(:resolve).raises(StandardError, "resolution boom")

    assert_no_difference [ "Security.count", "Entry.count" ] do
      entry = create_activity("dividend", date: Date.current, amount: 5, manual_ticker: "BOOMTEST")

      assert_not entry.persisted?
      assert_includes entry.errors.attribute_names, :base
      assert_includes entry.errors[:base], I18n.t("trades.form.dividend_requires_security")
    end
  end

  test "a dividend after-save failure surfaces as-is and keeps the saved entry" do
    Security.stubs(:search_provider).returns([])
    Entry.any_instance.stubs(:lock_saved_attributes!).raises(StandardError, "after-save boom")

    assert_difference "Entry.count", 1 do
      error = assert_raises(StandardError) do
        create_activity("dividend", date: Date.current, amount: 5, manual_ticker: "AFTERSAVETEST")
      end

      assert_equal "after-save boom", error.message
    end
  end

  # Resolution schedules SecurityPlaceholderSettlementJob for a ticker with
  # both a pending placeholder and a listed security; ApplicationJob defers
  # that enqueue until the entry's transaction commits. A queue failure at
  # that point must surface — the dividend is already saved — not be
  # reported as dividend_requires_security, which would invite a duplicate
  # on retry. Here the deferred enqueue fires when the
  # Entry.transaction(requires_new: true) savepoint in
  # save_entry_in_transaction completes inside the outer fixture
  # transaction; in the web path the real commit runs it. (The
  # resolver_test.rb assert_enqueued_with test is not the same mechanism:
  # it calls resolve directly, and the fixture transaction is not
  # joinable, so its enqueue is not deferred at all.)
  test "a dividend whose deferred settlement enqueue fails at commit surfaces the failure and keeps the saved entry" do
    Security.create!(ticker: "PNDY", offline: true, offline_reason: "resolution_pending")
    Security.create!(ticker: "PNDY", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    stub_listed_search("PNDY")
    # app/jobs/application_job.rb sets enqueue_after_transaction_commit =
    # true (inherited by SecurityPlaceholderSettlementJob), so perform_later
    # registers the job's enqueue as a transaction commit callback rather
    # than calling it inline. job.enqueue's queue boundary is
    # queue_adapter.enqueue(job), with queue_adapter resolved through the
    # job's own class — so stubbing only
    # SecurityPlaceholderSettlementJob.queue_adapter reroutes only this
    # job's (deferred) enqueue, while every other job still resolves the
    # real adapter from its own class. The framework sends only
    # SecurityPlaceholderSettlementJob instances to this adapter, so it can
    # raise unconditionally.
    SecurityPlaceholderSettlementJob.stubs(:queue_adapter).returns(FailingSettlementQueueAdapter.new)

    assert_difference "Entry.count", 1 do
      error = assert_raises(StandardError) do
        create_activity("dividend", date: Date.current, amount: 5, manual_ticker: "PNDY")
      end

      assert_equal "queue unavailable", error.message
    end

    # Fixtures contain no PNDY security or trade, so this match can only be
    # the entry saved above.
    dividend_entry = @account.entries.reload.find do |entry|
      entry.entryable.is_a?(Trade) && entry.entryable.security.ticker == "PNDY"
    end

    assert dividend_entry&.persisted?
    assert_equal "Dividend", dividend_entry&.entryable&.investment_activity_label
  end

  test "dividend, interest and fee entries that fail to save do not leave a new security behind" do
    Security.stubs(:search_provider).returns([])

    %w[dividend interest fee].each do |type|
      assert_no_difference [ "Security.count", "Entry.count" ], type do
        assert_not create_activity(type, date: nil, amount: 5, manual_ticker: "ORPHANTEST").persisted?, type
      end
    end
  end

  private
    # Same search stub as Security::ResolverTest#stub_listed_search, minus
    # what this scenario never reaches: resolution reads the listed row
    # from the stubbed search and, that row not being offline, never asks
    # for its price provider, so no provider_for stub is needed.
    def stub_listed_search(symbol)
      Security.stubs(:search_provider).with { |query, **| query == symbol }.returns([
        Security.new(ticker: symbol, name: "Pending Co", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
      ])
    end

    def create_activity(type, **attributes)
      Trade::CreateForm.new(account: @account, type: type, currency: "USD", **attributes).create
    end
end
