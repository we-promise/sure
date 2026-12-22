require "test_helper"

class AssetTransferLinksControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
    @out = movement(accounts(:investment), -2)
    @in = movement(accounts(:depository), 2)
  end

  test "requires preview access and hides the drawer entry point" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get new_trade_asset_transfer_link_path(@out)
    assert_redirected_to root_path
    get trade_path(@out)
    assert_response :success
    assert_no_match "Review transfer", response.body
  end

  test "reviews, confirms and unlinks a matching movement" do
    get new_trade_asset_transfer_link_path(@out)
    assert_response :success
    assert_select "option[value=?]", @in.id

    post trade_asset_transfer_link_path(@out), params: { candidate_id: @in.id }
    assert_response :redirect
    assert_equal 1, AssetTransferLink.count

    get new_trade_asset_transfer_link_path(@out)
    assert_response :success
    assert_select "form[action=?]", trade_asset_transfer_link_path(@out)

    delete trade_asset_transfer_link_path(@out)
    assert_response :redirect
    assert_equal 0, AssetTransferLink.count
  end

  test "does not accept an inaccessible account as counterpart" do
    @in.account.update!(owner: users(:family_member))
    post trade_asset_transfer_link_path(@out), params: { candidate_id: @in.id }
    assert_redirected_to account_path(@out.account)
    assert_equal I18n.t("asset_transfer_links.create.failed"), flash[:alert]
    assert_equal 0, AssetTransferLink.count
  end

  test "explains when a previously suggested movement is no longer available" do
    get new_trade_asset_transfer_link_path(@out)
    assert_select "option[value=?]", @in.id
    @in.entryable.update!(qty: 1)
    post trade_asset_transfer_link_path(@out), params: { candidate_id: @in.id }
    assert_redirected_to account_path(@out.account)
    assert_equal I18n.t("asset_transfer_links.create.failed"), flash[:alert]
    assert_equal 0, AssetTransferLink.count
  end

  test "marks a changed link for review even if the date was removed" do
    AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: users(:family_admin))
    @in.update_column(:date, nil)
    get new_trade_asset_transfer_link_path(@out)
    assert_response :success
    assert_match "changed after confirmation", response.body
  end

  test "does not disclose or unlink a linked account after access is removed" do
    AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: users(:family_admin))
    @in.account.update!(owner: users(:family_member))
    get new_trade_asset_transfer_link_path(@out)
    assert_response :success
    assert_no_match @in.account.name, response.body
    delete trade_asset_transfer_link_path(@out)
    assert_response :not_found
    assert_equal 1, AssetTransferLink.count
  end

  private
    def movement(account, qty)
      trade = Trade.create!(security: securities(:aapl), qty: qty, price: 1, currency: "USD", investment_activity_label: "Transfer")
      account.entries.create!(entryable: trade, name: "Asset transfer", amount: 0, currency: "USD", date: Date.current)
    end
end
