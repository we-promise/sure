# frozen_string_literal: true

require "test_helper"

# Redbark's translations sit under the keys the provider kit reads. Missing
# translations fall back to English without failing a test, so each kept
# translation is checked directly.
class RedbarkItem::LocalesTest < ActiveSupport::TestCase
  KIT_KEYS = %w[
    default_connection_name
    select_accounts.configure_name_in_redbark select_existing_account.configure_name_in_redbark
    select_accounts.no_api_token select_existing_account.no_api_token
    link_existing_account.no_api_token setup_accounts.no_api_token link_accounts.no_api_token
    setup_required.setup_steps setup_required.setup_step_1_html setup_required.setup_step_2_html
    setup_required.setup_step_3 setup_required.setup_step_4
    complete_account_setup.creation_failed_count
  ].freeze

  ORPHANED_KEYS = %w[
    select_accounts.configure_name_in_provider select_existing_account.configure_name_in_provider
    select_accounts.no_api_key select_existing_account.no_api_key
    link_existing_account.no_api_key setup_accounts.no_api_key
  ].freeze

  test "every locale keeps its translations under the keys the kit reads" do
    locales.each do |locale|
      missing = KIT_KEYS.reject { |key| I18n.exists?("redbark_items.#{key}", locale, fallback: false) }
      assert_empty missing, "#{locale} is missing #{missing.join(", ")}"
    end
  end

  test "no locale keeps keys nothing reads" do
    (locales + [ :en ]).each do |locale|
      orphaned = ORPHANED_KEYS.select { |key| I18n.exists?("redbark_items.#{key}", locale, fallback: false) }
      assert_empty orphaned, "#{locale} still has #{orphaned.join(", ")}"
    end
  end

  test "carried translations keep their wording" do
    assert_equal "Conexión de Redbark", I18n.t("redbark_items.default_connection_name", locale: :es)
    assert_equal I18n.t("redbark_items.default_name", locale: :es), I18n.t("redbark_items.default_connection_name", locale: :es)
    assert_equal "No se puede importar; configura el nombre de la cuenta en Redbark", I18n.t("redbark_items.select_accounts.configure_name_in_redbark", locale: :es)
    assert_equal "No se encontró la clave API de Redbark. Configúrala en Ajustes del proveedor.", I18n.t("redbark_items.link_existing_account.no_api_token", locale: :es)
    assert_equal "La clave API de Redbark no está configurada. Revisa la configuración de tu conexión.", I18n.t("redbark_items.setup_accounts.no_api_token", locale: :es)
    assert_equal "La clave API de Redbark no está configurada. Configúrala en Ajustes.", I18n.t("redbark_items.link_accounts.no_api_token", locale: :es)
    assert_equal "Busca la sección de <strong>Redbark</strong>", I18n.t("redbark_items.setup_required.setup_step_2_html", locale: :es)
    assert_equal "Trag deinen Redbark-API-Key ein", I18n.t("redbark_items.setup_required.setup_step_3", locale: :de)
    assert_equal "No se pudo crear 1 cuenta.", I18n.t("redbark_items.complete_account_setup.creation_failed_count", count: 1, locale: :es)
    assert_equal "No se pudieron crear 3 cuentas.", I18n.t("redbark_items.complete_account_setup.creation_failed_count", count: 3, locale: :es)
    assert_equal "3 Konto/Konten ließen sich nicht anlegen.", I18n.t("redbark_items.complete_account_setup.creation_failed_count", count: 3, locale: :de)
  end

  private
    def locales
      Dir[Rails.root.join("config/locales/views/redbark_items/*.yml")].map { |path| File.basename(path, ".yml").to_sym } - [ :en ]
    end
end
