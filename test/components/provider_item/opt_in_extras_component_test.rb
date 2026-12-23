# frozen_string_literal: true

require "test_helper"

# The components' opt-in extras, rendered for Lunch Flow: a card that asks for
# new credentials, and extra fields on each account in setup.
class ProviderItem::OptInExtrasComponentTest < ActiveSupport::TestCase
  setup do
    @item = lunchflow_items(:one)
    Current.stubs(:user).returns(users(:family_admin))
    I18n.backend.store_translations(:en, lunchflow_items: { lunchflow_item: { requires_update: "Needs new key", update_credentials: "Replace key" } })
  end

  teardown do
    I18n.reload!
  end

  test "the card shows the requires-update state and its link only when the connection reports it" do
    default_html = render_card
    @item.stubs(:credentials_update_required?).returns(true)
    flagged = Nokogiri::HTML5.fragment(render_card)

    assert_not_includes default_html, "Needs new key"
    assert_not_includes default_html, "Replace key"
    assert_includes flagged.text, "Needs new key"
    link = flagged.css("a").find { |anchor| anchor.text.include?("Replace key") }
    assert link, "the card links to the credentials"
    assert_equal Rails.application.routes.url_helpers.settings_providers_path, link["href"]
  end

  test "the card's requires-update state gives way to a sync in progress" do
    @item.stubs(:credentials_update_required?).returns(true)
    @item.stubs(:syncing?).returns(true)

    html = render_card

    assert_not_includes html, "Needs new key"
    assert_includes html, "Syncing..."
  end

  test "setup renders a provider's extra fields once for each account" do
    accounts = [ @item.lunchflow_accounts.first, @item.lunchflow_accounts.first.dup.tap { |account| account.update!(account_id: "second-extra") } ]
    extra_fields = ->(provider_account) { ActionController::Base.helpers.tag.input(name: "account_extras[#{provider_account.id}][note]") }

    default_page = Nokogiri::HTML5.fragment(render_setup(accounts))
    page = Nokogiri::HTML5.fragment(render_setup(accounts, extra_fields: extra_fields))

    assert_empty default_page.css(%(input[name^="account_extras"]))
    accounts.each do |account|
      assert_equal 1, page.css(%(input[name="account_extras[#{account.id}][note]"])).size, "#{account.name}: one extra field"
    end
  end

  private
    def render_card
      ApplicationController.render(ProviderItem::CardComponent.new(item: @item, visible_accounts: []), layout: false)
    end

    def render_setup(accounts, **options)
      flow = LunchflowItem::AccountFlow.new(family: @item.family, item: @item)
      ApplicationController.render(
        ProviderItem::AccountSetupComponent.new(
          item: @item,
          provider_accounts: accounts,
          api_error: nil,
          account_type_options: flow.account_type_options,
          displayable_account_type_options: flow.displayable_account_type_options,
          subtype_options: flow.subtype_options,
          defaults: accounts.to_h { |account| [ account.id, { account_type: "skip", depository_subtype: "" } ] },
          **options
        ),
        layout: false
      )
    end
end
