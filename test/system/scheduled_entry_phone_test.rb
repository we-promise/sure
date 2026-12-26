require "application_system_test_case"

# The Scheduled pill and its info icon kept their full width, so on a phone the
# name got what was left: about one word and an ellipsis.
class ScheduledEntryPhoneTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    @transaction = create_transaction(account: accounts(:depository), name: "Whole Foods", date: 2.days.from_now.to_date, amount: 84.2)
    @trade = create_trade(securities(:aapl), account: accounts(:investment), qty: 1, date: 2.days.from_now.to_date, price: 200)
    @trade.update!(name: "Buy AAPL")
  end

  teardown { page.current_window.resize_to(1400, 1400) }

  test "a scheduled entry shows its whole name on a phone" do
    [ 390, 360 ].each do |width|
      page.current_window.resize_to(width, 844)
      each_scheduled_row do |row, entry|
        name = row.find("a", text: entry.name)
        assert_equal 0, name.evaluate_script("this.parentElement.scrollWidth - this.parentElement.clientWidth"),
                     "#{entry.name} at #{width}px: some of the name is cut off"
        assert row.has_css?("[data-testid=scheduled-icon] svg"), "#{entry.name} at #{width}px: nothing marks it as scheduled"
      end
    end
  end

  test "a wide screen keeps the Scheduled pill" do
    each_scheduled_row do |row, entry|
      assert row.has_text?(I18n.t("transactions.transaction.scheduled")), entry.name
      assert row.has_no_css?("[data-testid=scheduled-icon]"), entry.name
    end
  end

  private
    def each_scheduled_row
      { transactions_path => @transaction, account_path(accounts(:investment), tab: "activity") => @trade }.each do |path, entry|
        visit path
        yield find("turbo-frame##{dom_id(entry)}"), entry
      end
    end
end
