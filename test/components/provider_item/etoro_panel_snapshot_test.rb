# frozen_string_literal: true

require "test_helper"

# eToro keeps its own settings panel: ProviderItem::PanelComponent has no
# place for its price-holdings-with-eToro preference or the deletion warning
# about recorded copies. These snapshots record the panel as it is on the kit.
class ProviderItem::EtoroPanelSnapshotTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    travel_to Time.zone.parse("2026-11-15 12:00:00")
    @item = etoro_items(:configured_item)
    Current.stubs(:user).returns(users(:family_admin))
    Current.stubs(:family).returns(@item.family)
  end

  CASES = {
    "etoro_panel_without_connections" => { items: :none },
    "etoro_panel_with_connection" => { items: :configured },
    "etoro_panel_requires_update_with_error" => { items: :configured, requires_update: true, error: "eToro rejected the keys" },
    "etoro_panel_syncing" => { items: :configured, syncing: true }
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
      items = { none: EtoroItem.none, configured: EtoroItem.where(id: @item.id) }.fetch(options[:items])

      ApplicationController.render(partial: "settings/providers/etoro_panel", locals: { etoro_items: items, error_message: options[:error] })
    end
end
