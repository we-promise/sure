require "application_system_test_case"

class AssetTransferLinksTest < ApplicationSystemTestCase
  setup do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in user
    @out = movement(accounts(:investment), -2)
    @in = movement(accounts(:depository), 2)
  end

  test "reviews and unlinks an asset transfer" do
    visit trade_path(@out)
    find("summary", text: /asset transfer/i).click
    click_link "Review transfer"
    select "#{@in.account.name} — #{I18n.l(@in.date)} — 2 units", from: "Matching movement"
    click_button "Confirm link"
    assert_text "Asset movements linked"

    visit new_trade_asset_transfer_link_path(@out)
    assert_text "This movement is linked"
    click_button "Unlink movements"
    assert_text "Asset movements unlinked"
  end

  private
    def movement(account, qty)
      trade = Trade.create!(security: securities(:aapl), qty: qty, price: 1, currency: "USD", investment_activity_label: "Transfer")
      account.entries.create!(entryable: trade, name: "Asset transfer", amount: 0, currency: "USD", date: Date.current)
    end
end
