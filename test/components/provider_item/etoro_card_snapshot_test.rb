# frozen_string_literal: true

require "test_helper"

# eToro keeps its own card partial: ProviderItem::CardComponent has no place
# for its display mode rows or the deletion warning about recorded copies.
# These snapshots record the partial as it is on the kit, so moving it onto
# the component later can be checked the way Mercury's and Lunch Flow's were.
class ProviderItem::EtoroCardSnapshotTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    travel_to Time.zone.parse("2026-11-15 12:00:00")
    @item = etoro_items(:configured_item)
    @item.class.any_instance.stubs(:last_synced_at).returns(3.hours.ago)
  end

  CASES = {
    "etoro_card_admin" => { user: :family_admin, visible: :all },
    "etoro_card_admin_with_linked_account" => { user: :family_admin, visible: :all, linked: true },
    "etoro_card_member_with_accounts" => { user: :family_member, visible: :linked, linked: true },
    "etoro_card_member_shown_one_of_two" => { user: :family_member, visible: :linked, linked: true, second_linked: true },
    "etoro_card_member_without_accounts" => { user: :family_member, visible: :none },
    "etoro_card_scheduled_for_deletion" => { user: :family_admin, visible: :all, deleting: true },
    "etoro_card_sync_error" => { user: :family_admin, visible: :all, linked: true, sync_error: "eToro rejected the keys" },
    "etoro_card_requires_update" => { user: :family_admin, visible: :all, linked: true, requires_update: true }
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
        account = @item.family.accounts.create!(name: "eToro Linked", balance: 12_000, currency: "USD", accountable: Investment.new)
        AccountProvider.create!(account: account, provider: etoro_accounts(:main_account))
      end
      if options[:second_linked]
        second = @item.etoro_accounts.create!(name: "eToro Second", etoro_account_id: "etoro_trading_2", currency: "USD")
        account = @item.family.accounts.create!(name: "eToro Second", balance: 300, currency: "USD", accountable: Investment.new)
        AccountProvider.create!(account: account, provider: second)
      end
      visible = { all: @item.accounts.to_a, linked: @item.accounts.select { |account| account.name == "eToro Linked" }, none: [] }.fetch(options[:visible])

      ApplicationController.render(partial: "etoro_items/etoro_item", locals: { etoro_item: @item, visible_accounts: visible })
    end
end
