# frozen_string_literal: true

require "test_helper"

# Monobank's translations sit under the keys the provider kit reads. Missing
# translations fall back to English without failing a test, so each kept
# translation is checked directly.
class MonobankItem::LocalesTest < ActiveSupport::TestCase
  KIT_KEYS = %w[
    default_connection_name
    link_accounts.no_api_token link_accounts.invalid_account_type
    select_existing_account.all_accounts_already_linked
    link_existing_account.provider_account_already_linked link_existing_account.missing_parameters
    setup_accounts.no_api_token
  ].freeze

  ORPHANED_KEYS = %w[
    provider_panel.default_connection_name
    link_accounts.no_credentials_configured link_accounts.unsupported_account_type
    select_existing_account.no_accounts_found
    link_existing_account.monobank_account_already_linked link_existing_account.no_account_selected
    setup_accounts.no_credentials setup_accounts.choose_account_type_description
    destroy.unlink_failed
  ].freeze

  test "every locale keeps its translations under the keys the kit reads" do
    assert_operator locales.size, :>=, 12

    locales.each do |locale|
      missing = KIT_KEYS.reject { |key| I18n.exists?("monobank_items.#{key}", locale, fallback: false) }
      assert_empty missing, "#{locale} is missing #{missing.join(", ")}"
    end
  end

  test "no locale keeps keys nothing reads" do
    (locales + [ :en ]).each do |locale|
      orphaned = ORPHANED_KEYS.select { |key| I18n.exists?("monobank_items.#{key}", locale, fallback: false) }
      assert_empty orphaned, "#{locale} still has #{orphaned.join(", ")}"
    end
  end

  test "carried translations keep their wording" do
    assert_equal "Підключення Monobank", I18n.t("monobank_items.default_connection_name", locale: :uk)
    assert_equal "Monobank не підтримує цей тип рахунку.", I18n.t("monobank_items.link_accounts.invalid_account_type", locale: :uk)
    assert_equal "Виберіть рахунок Monobank для підключення.", I18n.t("monobank_items.link_existing_account.missing_parameters", locale: :uk)
    assert_equal "Цей рахунок Monobank уже підключено.", I18n.t("monobank_items.link_existing_account.provider_account_already_linked", locale: :uk)
    assert_equal "Спершу налаштуйте доступ до Monobank.", I18n.t("monobank_items.setup_accounts.no_api_token", locale: :uk)
  end

  private
    def locales
      Dir[Rails.root.join("config/locales/views/monobank_items/*.yml")].map { |path| File.basename(path, ".yml").to_sym } - [ :en ]
    end
end
