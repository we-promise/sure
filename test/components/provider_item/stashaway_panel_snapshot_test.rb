# frozen_string_literal: true

require "test_helper"

# StashAway keeps its own settings panel: ProviderItem::PanelComponent is a
# credential form, and a StashAway connection signs in with a password and,
# when StashAway asks for one, an SMS code. These snapshots record the panel
# as it is on the kit.
class ProviderItem::StashawayPanelSnapshotTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    travel_to Time.zone.parse("2026-11-15 12:00:00")
    @item = stashaway_items(:connected)
    Current.stubs(:user).returns(users(:family_admin))
    Current.stubs(:family).returns(@item.family)
  end

  CASES = {
    "stashaway_panel_without_connections" => { items: :none },
    "stashaway_panel_with_connection" => { items: :connected },
    "stashaway_panel_waiting_for_code" => { items: :connected, awaiting_code: true },
    "stashaway_panel_sign_in_required_with_error" => { items: :connected, signed_out: true, error: "StashAway refused the password" },
    "stashaway_panel_syncing" => { items: :connected, syncing: true }
  }.freeze

  CASES.each do |name, options|
    test "#{name}: the panel partial renders as recorded" do
      assert_matches_provider_item_snapshot(name, render_panel(options))
    end
  end

  private
    def render_panel(options)
      @item.update_columns(status: "requires_update", api_token: nil) if options[:signed_out] || options[:awaiting_code]
      @item.update_columns(pending_login_token: "login-token", pending_login_started_at: 1.minute.ago) if options[:awaiting_code]
      @item.class.any_instance.stubs(:syncing?).returns(true) if options[:syncing]
      items = { none: StashawayItem.none, connected: StashawayItem.where(id: @item.id) }.fetch(options[:items])

      ApplicationController.render(partial: "settings/providers/stashaway_panel", locals: { stashaway_items: items, error_message: options[:error] })
    end
end
