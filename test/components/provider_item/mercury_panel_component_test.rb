# frozen_string_literal: true

require "test_helper"

class ProviderItem::MercuryPanelComponentTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    travel_to Time.zone.parse("2026-11-15 12:00:00")
    @item = mercury_items(:one)
    Current.stubs(:user).returns(users(:family_admin))
    Current.stubs(:family).returns(@item.family)
  end

  CASES = {
    "mercury_panel_without_connections" => { items: :none },
    "mercury_panel_with_connection" => { items: :one },
    "mercury_panel_syncing_with_error" => { items: :one, syncing: true, error: "Token rejected" }
  }.freeze

  CASES.each do |name, options|
    test "#{name}: the panel partial renders as before" do
      assert_matches_provider_item_snapshot(name, render_panel(options))
    end
  end

  test "the Mercury panel renders through ProviderItem::PanelComponent" do
    ProviderItem::PanelComponent.any_instance.expects(:before_render).once

    render_panel(items: :one)
  end

  test "a restricted admin sees the connection summary only after gaining access to its linked account" do
    account = accounts(:depository)
    account.update!(owner: users(:family_member))
    account.account_shares.where(user: users(:family_admin)).delete_all
    AccountProvider.create!(provider: @item.mercury_accounts.first, account: account)
    MercuryItem.any_instance.stubs(:sync_status_summary).returns("Connection-wide totals")

    assert_not_includes render_panel(items: :one), "Connection-wide totals"
    account.account_shares.create!(user: users(:family_admin), permission: :read_only)
    assert_includes render_panel(items: :one), "Connection-wide totals"
  end

  test "the Mercury panel's Disconnect button is labelled with the connection's name" do
    labels = Nokogiri::HTML.fragment(render_panel(items: :one)).css("button[aria-label]").map { |button| button["aria-label"] }

    assert_equal [ "Disconnect #{@item.name}" ], labels
  end

  private
    def render_panel(options)
      @item.class.any_instance.stubs(:syncing?).returns(true) if options[:syncing]
      items = options[:items] == :none ? @item.class.none : @item.class.where(id: @item.id)

      ApplicationController.render(partial: "settings/providers/mercury_panel", locals: { mercury_items: items, error_message: options[:error] })
    end
end
