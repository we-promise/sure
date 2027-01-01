require "application_system_test_case"

# Currencies grouped with spaces ("1 234 567,89 kr") offer the browser a line
# break inside the amount, so a narrow row used to split it over several lines.
class ActivityRowAmountWrapTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    ensure_tailwind_build
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: true, show_ai_sidebar: false)

    @account = accounts(:investment)
    @account.update_columns(currency: "SEK")
    date = 1.day.ago.to_date

    # A row protected from sync also reserves room for its hidden lock icon.
    @trade = create_trade(securities(:aapl), account: @account, qty: 1, price: 1_234_567.89, currency: "SEK", date: date)
    @trade.update!(name: "Buy 1.0 shares of Example Global Index Fund", user_modified: true)
    @valuation = create_valuation(account: @account, amount: 1_234_567.89, currency: "SEK", date: date, name: "Balance update for the example account")
    @split_parent = create_transaction(account: @account, amount: 1_234_567.89, currency: "SEK", date: date, name: "Example split purchase")
    @split_parent.split!([
      { name: "First part", amount: 1_000_000, category_id: nil },
      { name: "Second part", amount: 234_567.89, category_id: nil }
    ])
  end

  teardown { page.current_window.resize_to(1400, 1400) }

  test "amounts stay on one line and clear of the rest of the row" do
    [ 375, 1024 ].each do |width|
      page.current_window.resize_to(width, 900)
      visit account_path(@account, tab: "activity")

      [ @trade, @valuation, @split_parent ].each do |entry|
        link = find("a", text: entry.name)
        amount = link.find(:xpath, "ancestor::div[contains(@class, 'grid-cols-12')][1]").find("p.privacy-sensitive")
        layout = page.evaluate_script(<<~JS, link, amount)
          (function(link, amount) {
            const range = document.createRange()
            range.selectNodeContents(amount)
            const name = link.parentElement.getBoundingClientRect()
            const box = range.getBoundingClientRect()
            const badge = [...amount.closest("[class*=grid-cols-12]").querySelectorAll("button")].find((button) => button.offsetParent)?.getBoundingClientRect()
            return {
              lines: new Set([...range.getClientRects()].map((rect) => Math.round(rect.top))).size,
              clearsName: name.right <= box.left,
              clearsBadge: !badge || badge.right <= box.left
            }
          })(arguments[0], arguments[1])
        JS

        assert_equal({ "lines" => 1, "clearsName" => true, "clearsBadge" => true }, layout, "#{entry.name} at #{width}px")
      end
    end
  end
end
