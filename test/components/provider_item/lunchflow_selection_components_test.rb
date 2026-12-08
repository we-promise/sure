# frozen_string_literal: true

require "test_helper"

class ProviderItem::LunchflowSelectionComponentsTest < ActiveSupport::TestCase
  include ProviderItemSnapshots

  setup do
    @item = lunchflow_items(:one)
    Current.stubs(:user).returns(users(:family_admin))
    @accounts = [
      { id: 101, name: "Everyday Checking", institution_name: "Example Bank", iban: "••••5555", currency: "GBP", status: "ACTIVE" },
      { id: 102, name: "Joint Savings", institution_name: "Example & Co", currency: "EUR", status: "DISCONNECTED" },
      { id: 103, name: "", institution_name: "Example Bank", currency: "GBP", status: "ACTIVE" }
    ]
  end

  test "lunchflow_select_accounts renders as before" do
    html = render_template("lunchflow_items/select_accounts", lunchflow_item: @item, available_accounts: @accounts, accountable_type: "Depository", return_to: "/accounts")

    assert_matches_provider_item_snapshot("lunchflow_select_accounts", html)
  end

  test "lunchflow_select_accounts_without_names renders as before" do
    html = render_template("lunchflow_items/select_accounts", lunchflow_item: @item, available_accounts: [ @accounts.last ], accountable_type: "Depository", return_to: nil)

    assert_matches_provider_item_snapshot("lunchflow_select_accounts_without_names", html)
  end

  test "the submit button is disabled only when no account can be selected" do
    blank_only = render_template("lunchflow_items/select_accounts", lunchflow_item: @item, available_accounts: [ @accounts.last ], accountable_type: "Depository", return_to: nil)
    with_named = render_template("lunchflow_items/select_accounts", lunchflow_item: @item, available_accounts: [ @accounts.first, @accounts.last ], accountable_type: "Depository", return_to: nil)

    assert_equal 1, Nokogiri::HTML.fragment(blank_only).css("button[type=submit][disabled]").size
    assert_equal 0, Nokogiri::HTML.fragment(with_named).css("button[type=submit][disabled]").size
  end

  test "lunchflow_select_existing_account renders as before" do
    account = @item.family.accounts.create!(name: "Manual checking", balance: 0, currency: "USD", accountable: Depository.new)
    html = render_template("lunchflow_items/select_existing_account", lunchflow_item: @item, available_accounts: @accounts, account: account, return_to: nil)

    assert_matches_provider_item_snapshot("lunchflow_select_existing_account", html.gsub(account.id, "ACCOUNT"))
  end

  test "lunchflow_api_error renders as before" do
    html = ApplicationController.render(partial: "lunchflow_items/api_error", locals: { error_message: "Unauthorized", return_path: "/accounts/new" })

    assert_matches_provider_item_snapshot("lunchflow_api_error", html)
  end

  test "lunchflow_setup_required renders as before" do
    assert_matches_provider_item_snapshot("lunchflow_setup_required", ApplicationController.render(partial: "lunchflow_items/setup_required"))
  end

  test "the Lunch Flow selection pages and dialogs render through the shared components" do
    [ ProviderItem::AccountSelectionComponent, ProviderItem::ApiErrorComponent, ProviderItem::SetupRequiredComponent ].each do |component|
      component.any_instance.expects(:before_render).at_least_once
    end

    render_template("lunchflow_items/select_accounts", lunchflow_item: @item, available_accounts: @accounts, accountable_type: "Depository", return_to: nil)
    ApplicationController.render(partial: "lunchflow_items/api_error", locals: { error_message: "x", return_path: nil })
    ApplicationController.render(partial: "lunchflow_items/setup_required")
  end

  test "snapshot normalization preserves an empty authenticity field" do
    assert_equal 'id="authenticity_token" value=""', normalise_provider_item_html('id="authenticity_token" value=""').strip
    assert_equal 'id="authenticity_token" value="CSRF"', normalise_provider_item_html('id="authenticity_token" value="example"').strip
  end

  private
    def render_template(template, **assigns)
      ApplicationController.render(template: template, assigns: assigns, layout: false)
    end
end
