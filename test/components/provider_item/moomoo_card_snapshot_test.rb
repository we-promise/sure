# frozen_string_literal: true

require "test_helper"

# moomoo keeps its own card partial: ProviderItem::CardComponent has no place
# for its Reconnect button, Change accounts item or history backfill note.
# These snapshots record the partial as it is on the kit, so moving it onto
# the component later can be checked the way Mercury's and Lunch Flow's were.
class ProviderItem::MoomooCardSnapshotTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    travel_to Time.zone.parse("2026-11-15 12:00:00")
    @item = moomoo_items(:connected_item)
    @item.class.any_instance.stubs(:last_synced_at).returns(3.hours.ago)
  end

  CASES = {
    "moomoo_card_admin" => { user: :family_admin, visible: :all },
    "moomoo_card_admin_with_linked_account" => { user: :family_admin, visible: :all, linked: true },
    "moomoo_card_member_with_accounts" => { user: :family_member, visible: :linked, linked: true },
    "moomoo_card_member_shown_one_of_two" => { user: :family_member, visible: :linked, linked: true, second_linked: true },
    "moomoo_card_member_without_accounts" => { user: :family_member, visible: :none },
    "moomoo_card_scheduled_for_deletion" => { user: :family_admin, visible: :all, deleting: true },
    "moomoo_card_sync_error" => { user: :family_admin, visible: :all, linked: true, sync_error: "Token expired" },
    "moomoo_card_reconnect_required" => { user: :family_admin, visible: :all, linked: true, requires_update: true }
  }.freeze

  CASES.each do |name, options|
    test "#{name}: the card partial renders as recorded" do
      assert_matches_provider_item_snapshot(name, render_card(options))
    end
  end

  private
    def render_card(options)
      Current.stubs(:user).returns(users(options[:user]))
      @item.update_columns(scheduled_for_deletion: true) if options[:deleting]
      @item.update_columns(status: "requires_update") if options[:requires_update]
      @item.class.any_instance.stubs(:sync_error).returns(options[:sync_error]) if options[:sync_error]
      if options[:linked]
        account = @item.family.accounts.create!(name: "moomoo SG Linked", balance: 10_000, currency: "SGD", accountable: Investment.new)
        AccountProvider.create!(account: account, provider: moomoo_accounts(:main_account))
      end
      if options[:second_linked]
        second = @item.moomoo_accounts.create!(name: "moomoo US ••7890", moomoo_account_id: "9876543210987654", account_kind: "securities", currency: "USD", enable_markets: [ 2 ])
        account = @item.family.accounts.create!(name: "moomoo US", balance: 300, currency: "USD", accountable: Investment.new)
        AccountProvider.create!(account: account, provider: second)
      end
      visible = { all: @item.accounts.to_a, linked: @item.accounts.select { |account| account.name == "moomoo SG Linked" }, none: [] }.fetch(options[:visible])

      ApplicationController.render(partial: "moomoo_items/moomoo_item", locals: { moomoo_item: @item, visible_accounts: visible })
    end
end
