# frozen_string_literal: true

require "test_helper"

# The shared controller's opt-in extras, exercised through Lunch Flow: the
# extra setup fields a provider declares, and resetting a connection whose
# credentials are replaced.
class ProviderItemsControllerExtrasTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @item = lunchflow_items(:one)
    @item.lunchflow_accounts.destroy_all
    @own = @item.lunchflow_accounts.create!(account_id: "own-1", name: "Own", currency: "USD", account_status: "reported")
  end

  test "completing setup passes only the declared extra fields, without blanks" do
    LunchflowItem::AccountFlow.stubs(:setup_extra_fields).returns([ :account_status ])
    blank = @item.lunchflow_accounts.create!(account_id: "blank-1", name: "Blank", currency: "USD", account_status: "reported")
    LunchflowItem.any_instance.stubs(:sync_later)

    post complete_account_setup_lunchflow_item_path(@item), params: {
      account_types: { @own.id => "Depository", blank.id => "Depository" },
      account_extras: {
        @own.id => { account_status: "chosen", name: "Renamed by the form" },
        blank.id => { account_status: "" }
      }
    }

    @own.reload
    assert_equal [ "chosen", "Own" ], [ @own.account_status, @own.name ]
    assert_equal "reported", blank.reload.account_status
    assert @own.account_provider.present?
  end

  test "completing setup ignores extra fields a provider does not declare" do
    LunchflowItem.any_instance.stubs(:sync_later)

    post complete_account_setup_lunchflow_item_path(@item), params: {
      account_types: { @own.id => "Depository" },
      account_extras: { @own.id => { account_status: "chosen" } }
    }

    assert @own.reload.account_provider.present?
    assert_equal "reported", @own.account_status
  end

  test "removing a connection whose accounts cannot all be unlinked keeps it and says so" do
    AccountProvider.create!(account: @item.family.accounts.create!(name: "Linked", balance: 0, currency: "USD", accountable: Depository.new), provider: @own)
    AccountProvider.any_instance.stubs(:destroy!).raises(ActiveRecord::RecordNotDestroyed, "locked")
    LunchflowItem.any_instance.expects(:destroy_later).never

    delete lunchflow_item_path(@item)

    assert_redirected_to accounts_path
    assert_equal "Could not unlink 1 account. Please try again.", flash[:alert]
    assert_not @item.reload.scheduled_for_deletion?
  end

  test "completing setup does not remember an account whose type the provider cannot create" do
    unsupported = @item.lunchflow_accounts.create!(account_id: "crypto-1", name: "Crypto", currency: "USD")
    LunchflowItem::AccountFlow.any_instance.expects(:remember_skipped_account).with { |provider_account| provider_account.id == @own.id }.once

    post complete_account_setup_lunchflow_item_path(@item), params: {
      account_types: { @own.id => "skip", unsupported.id => "Crypto" }
    }

    assert_redirected_to accounts_path
    assert_equal "All accounts were skipped. No accounts were created.", flash[:notice]
  end

  test "new credentials reset the status and sync, for a provider that opts in" do
    LunchflowItemsController.any_instance.stubs(:resync_on_new_credentials?).returns(true)
    @item.update!(status: :requires_update)
    LunchflowItem.any_instance.stubs(:syncing?).returns(false)
    LunchflowItem.any_instance.expects(:sync_later).once

    patch lunchflow_item_path(@item), params: { lunchflow_item: { api_key: "lf-rotated-key" } }, as: :turbo_stream

    assert @item.reload.good?
    assert_equal "lf-rotated-key", @item.api_key
  end

  test "new credentials on a connection already syncing reset the status without a second sync" do
    LunchflowItemsController.any_instance.stubs(:resync_on_new_credentials?).returns(true)
    @item.update!(status: :requires_update)
    LunchflowItem.any_instance.stubs(:syncing?).returns(true)
    LunchflowItem.any_instance.expects(:sync_later).never

    patch lunchflow_item_path(@item), params: { lunchflow_item: { api_key: "lf-rotated-key" } }, as: :turbo_stream

    assert @item.reload.good?
  end

  test "a change without new credentials neither resets nor syncs" do
    LunchflowItemsController.any_instance.stubs(:resync_on_new_credentials?).returns(true)
    @item.update!(status: :requires_update)
    LunchflowItem.any_instance.expects(:sync_later).never

    # base_url is cache-sensitive and reaches the update blank; a blank value is not new credentials.
    patch lunchflow_item_path(@item), params: { lunchflow_item: { name: "Renamed", api_key: "", base_url: "" } }, as: :turbo_stream

    assert @item.reload.requires_update?
    assert_equal "Renamed", @item.name
  end

  test "new credentials leave the status alone by default" do
    @item.update!(status: :requires_update)
    LunchflowItem.any_instance.expects(:sync_later).never

    patch lunchflow_item_path(@item), params: { lunchflow_item: { api_key: "lf-rotated-key" } }, as: :turbo_stream

    assert @item.reload.requires_update?
    assert_equal "lf-rotated-key", @item.api_key
  end
end
