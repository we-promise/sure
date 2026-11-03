# frozen_string_literal: true

require "test_helper"

# moomoo keeps its own settings panel: ProviderItem::PanelComponent is a
# credential form, and a moomoo connection comes from an OAuth consent. These
# snapshots record the panel as it is on the kit.
class ProviderItem::MoomooPanelSnapshotTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    travel_to Time.zone.parse("2026-11-15 12:00:00")
    @item = moomoo_items(:connected_item)
    @pending = moomoo_items(:pending_item)
    Current.stubs(:user).returns(users(:family_admin))
    Current.stubs(:family).returns(@item.family)
  end

  CASES = {
    "moomoo_panel_without_connections" => { items: :none },
    "moomoo_panel_with_connection" => { items: :connected },
    "moomoo_panel_waiting_for_authorization" => { items: :pending },
    "moomoo_panel_reconnect_required_with_error" => { items: :connected, requires_update: true, error: "moomoo refused the registration" },
    "moomoo_panel_syncing" => { items: :connected, syncing: true }
  }.freeze

  CASES.each do |name, options|
    test "#{name}: the panel partial renders as recorded" do
      assert_matches_provider_item_snapshot(name, render_panel(options))
    end
  end

  private
    def render_panel(options)
      @item.update_columns(status: "requires_update") if options[:requires_update]
      @item.class.any_instance.stubs(:syncing?).returns(true) if options[:syncing]
      items = { none: MoomooItem.none, connected: MoomooItem.where(id: @item.id), pending: MoomooItem.where(id: @pending.id) }.fetch(options[:items])

      ApplicationController.render(partial: "settings/providers/moomoo_panel", locals: { moomoo_items: items, error_message: options[:error] })
    end
end
