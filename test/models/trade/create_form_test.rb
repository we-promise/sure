require "test_helper"

class Trade::CreateFormTest < ActiveSupport::TestCase
  include GoalPledgeTestHelper

  setup do
    @account = accounts(:investment)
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

  test "dividend, interest and fee entries that fail to save do not leave a new security behind" do
    Security.stubs(:search_provider).returns([])

    %w[dividend interest fee].each do |type|
      assert_no_difference [ "Security.count", "Entry.count" ], type do
        assert_not create_activity(type, date: nil, amount: 5, manual_ticker: "ORPHANTEST").persisted?, type
      end
    end
  end

  private
    def create_activity(type, **attributes)
      Trade::CreateForm.new(account: @account, type: type, currency: "USD", **attributes).create
    end
end
