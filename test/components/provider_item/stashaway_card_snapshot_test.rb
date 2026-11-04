# frozen_string_literal: true

require "test_helper"

# StashAway keeps its own card partial: ProviderItem::CardComponent has no
# place for its sign-in warning, which sends an admin to the settings page.
# These snapshots record the partial as it is on the kit, so moving it onto
# the component later can be checked the way Mercury's and Lunch Flow's were.
class ProviderItem::StashawayCardSnapshotTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    travel_to Time.zone.parse("2026-11-15 12:00:00")
    @item = stashaway_items(:connected)
    @item.class.any_instance.stubs(:last_synced_at).returns(3.hours.ago)
  end

  CASES = {
    "stashaway_card_admin" => { user: :family_admin, visible: :all },
    "stashaway_card_admin_with_linked_account" => { user: :family_admin, visible: :all, linked: true },
    "stashaway_card_member_with_accounts" => { user: :family_member, visible: :linked, linked: true },
    "stashaway_card_member_shown_one_of_two" => { user: :family_member, visible: :linked, linked: true, second_linked: true },
    "stashaway_card_member_without_accounts" => { user: :family_member, visible: :none },
    "stashaway_card_scheduled_for_deletion" => { user: :family_admin, visible: :all, deleting: true },
    "stashaway_card_sync_error" => { user: :family_admin, visible: :all, linked: true, sync_error: "Portfolio read failed" },
    "stashaway_card_sign_in_needed" => { user: :family_admin, visible: :all, linked: true, signed_out: true },
    "stashaway_card_member_sign_in_needed" => { user: :family_member, visible: :linked, linked: true, signed_out: true }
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
      @item.update_columns(status: "requires_update", api_token: nil) if options[:signed_out]
      @item.class.any_instance.stubs(:sync_error).returns(options[:sync_error]) if options[:sync_error]
      if options[:linked]
        account = @item.family.accounts.create!(name: "StashAway Linked", balance: 1_020, currency: "SGD", accountable: Investment.new)
        AccountProvider.create!(account: account, provider: stashaway_accounts(:general))
      end
      if options[:second_linked]
        second = @item.stashaway_accounts.create!(name: "Simple SGD", group_key: "simple sgd|PERSONAL|SIMPLE", goal_type: "SIMPLE", funding_source: "PERSONAL", currency: "SGD")
        account = @item.family.accounts.create!(name: "StashAway Simple", balance: 300, currency: "SGD", accountable: Depository.new)
        AccountProvider.create!(account: account, provider: second)
      end
      visible = { all: @item.accounts.to_a, linked: @item.accounts.select { |account| account.name == "StashAway Linked" }, none: [] }.fetch(options[:visible])

      ApplicationController.render(partial: "stashaway_items/stashaway_item", locals: { stashaway_item: @item.reload, visible_accounts: visible })
    end
end
