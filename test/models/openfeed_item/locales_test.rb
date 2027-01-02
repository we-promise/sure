# frozen_string_literal: true

require "test_helper"

class OpenfeedItem::LocalesTest < ActiveSupport::TestCase
  # What the kit's controller and account flow read, as the provider generator's test lists it
  KIT_KEYS = %w[
    default_connection_name create.success update.success destroy.success errors.unexpected_error
    link_accounts.all_already_linked link_accounts.api_error link_accounts.invalid_account_names
    link_accounts.invalid_account_type link_accounts.link_failed link_accounts.no_accounts_selected
    link_accounts.no_api_token link_accounts.partial_invalid link_accounts.partial_success
    link_accounts.select_connection link_accounts.success
    link_existing_account.account_already_linked link_existing_account.api_error
    link_existing_account.invalid_account_name link_existing_account.missing_parameters
    link_existing_account.no_account_specified link_existing_account.no_api_token
    link_existing_account.provider_account_already_linked link_existing_account.provider_account_not_found
    link_existing_account.select_connection link_existing_account.success
    select_accounts.no_accounts_found select_accounts.no_api_token select_accounts.no_credentials_configured
    select_accounts.select_connection select_accounts.unexpected_error
    select_existing_account.account_already_linked select_existing_account.all_accounts_already_linked
    select_existing_account.no_account_specified select_existing_account.no_api_token
    select_existing_account.no_credentials_configured select_existing_account.select_connection
    select_existing_account.unexpected_error
    setup_accounts.api_error setup_accounts.no_api_token
    complete_account_setup.all_skipped complete_account_setup.creation_failed
    complete_account_setup.creation_failed_count complete_account_setup.no_accounts
    complete_account_setup.partial_skipped complete_account_setup.partial_success
    complete_account_setup.success complete_account_setup.unexpected_error
  ].freeze

  # What the kit's card, dialogs and setup page read
  COMPONENT_KEYS = %w[
    openfeed_item.delete openfeed_item.deletion_in_progress openfeed_item.error
    openfeed_item.no_accounts_description openfeed_item.no_accounts_title openfeed_item.requires_update
    openfeed_item.setup_action openfeed_item.setup_description openfeed_item.setup_needed
    openfeed_item.status openfeed_item.status_never openfeed_item.status_with_summary
    openfeed_item.syncing openfeed_item.update_credentials
    select_accounts.cancel select_accounts.configure_name_in_openfeed select_accounts.description
    select_accounts.link_accounts select_accounts.no_name_placeholder select_accounts.title
    select_existing_account.cancel select_existing_account.configure_name_in_openfeed
    select_existing_account.description select_existing_account.link_account
    select_existing_account.no_name_placeholder select_existing_account.title
    setup_accounts.account_type_label setup_accounts.all_accounts_linked setup_accounts.cancel
    setup_accounts.choose_account_type setup_accounts.create_accounts setup_accounts.creating_accounts
    setup_accounts.fetch_failed setup_accounts.no_accounts_to_setup setup_accounts.subtitle setup_accounts.title
    setup_accounts.account_types.skip setup_accounts.account_types.depository
    setup_accounts.account_types.credit_card setup_accounts.account_types.loan
    setup_accounts.subtype_labels.depository setup_accounts.subtype_labels.credit_card
    setup_accounts.subtype_labels.loan setup_accounts.subtype_messages.credit_card
    subtype_select.placeholder.subtype subtype_select.placeholder.type
    api_error.title api_error.heading api_error.common_issues api_error.settings_link
    api_error.invalid_token api_error.invalid_token_label
    api_error.expired_credentials api_error.expired_credentials_label
    api_error.permissions api_error.permissions_label
    api_error.network api_error.network_label api_error.service api_error.service_label
    setup_required.title setup_required.heading setup_required.description setup_required.setup_steps
    setup_required.steps.open_settings_html setup_required.steps.find_section_html
    setup_required.steps.enter_token setup_required.steps.return_to_link setup_required.settings_link
  ].freeze

  test "has every message the kit reads" do
    missing = (KIT_KEYS + COMPONENT_KEYS).reject { |key| I18n.exists?("openfeed_items.#{key}", :en) }

    assert_empty missing
  end

  test "setup counts accounts in the singular and the plural" do
    { "success" => "Successfully created", "creation_failed_count" => "Failed to create" }.each do |key, start|
      messages = [ 1, 2 ].map { |count| I18n.t("openfeed_items.complete_account_setup.#{key}", count: count) }

      assert_equal [ "#{start} 1 account.", "#{start} 2 accounts." ], messages
    end
  end

  test "names every subtype setup offers" do
    subtypes = { depository: Depository, loan: Loan }.flat_map { |type, model| model::SUBTYPES.keys.map { |key| "#{type}.#{key}" } }

    assert_empty subtypes.reject { |key| I18n.exists?("openfeed_items.setup_accounts.subtypes.#{key}", :en) }
  end
end
