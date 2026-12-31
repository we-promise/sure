# frozen_string_literal: true

require "test_helper"
require "uri"

class Provider::BybitAdapterTest < ActiveSupport::TestCase
  setup do
    bybit_items(:requires_update).update!(scheduled_for_deletion: true)
  end

  test "supports Crypto accounts only" do
    assert_equal %w[Crypto], Provider::BybitAdapter.supported_account_types
  end

  test "returns a fallback connection config when no credentials exist yet" do
    configs = Provider::BybitAdapter.connection_configs(family: families(:empty))

    assert_equal [ "bybit" ], configs.map { |config| config[:key] }
    assert_equal I18n.t("bybit_items.provider_connection.default_name"), configs.first[:name]
  end

  test "returns one connection config per credentialed item" do
    family = families(:dylan_family)
    first_item = bybit_items(:one)
    second_item = BybitItem.create!(family: family, name: "Second Bybit", api_key: "k2", api_secret: "s2")

    configs = Provider::BybitAdapter.connection_configs(family: family)

    assert_equal [ "bybit_#{second_item.id}", "bybit_#{first_item.id}" ], configs.map { |config| config[:key] }

    new_account_uri = URI.parse(configs.first[:new_account_path].call("Crypto", "/accounts"))
    assert_equal "/bybit_items/select_accounts", new_account_uri.path
    assert_includes new_account_uri.query, "bybit_item_id=#{second_item.id}"

    existing_account_uri = URI.parse(configs.first[:existing_account_path].call(accounts(:crypto).id))
    assert_equal "/bybit_items/select_existing_account", existing_account_uri.path
  end

  test "build_provider resolves the only connection, or the one named" do
    family = families(:dylan_family)
    item = bybit_items(:one)

    assert_equal "eu", Provider::BybitAdapter.build_provider(family: family).region

    other = BybitItem.create!(family: family, name: "Second Bybit", api_key: "k2", api_secret: "s2")
    assert_nil Provider::BybitAdapter.build_provider(family: family)
    assert_equal "global", Provider::BybitAdapter.build_provider(family: family, bybit_item_id: other.id).region
    assert_equal "eu", Provider::BybitAdapter.build_provider(family: family, bybit_item_id: item.id).region
  end

  test "institution metadata falls back to the item" do
    adapter = Provider::BybitAdapter.new(bybit_accounts(:one))

    assert_equal "Bybit", adapter.institution_name
    assert_equal "bybit.com", adapter.institution_domain
    assert_equal Rails.application.routes.url_helpers.sync_bybit_item_path(bybit_items(:one)), adapter.sync_path
  end
end
