# frozen_string_literal: true

require "test_helper"

class BybitItemTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = BybitItem.create!(family: @family, name: "My Bybit", api_key: "test_key", api_secret: "test_secret")
  end

  test "starts good, in the global region" do
    assert_equal "good", @item.status
    assert_equal "global", @item.region
  end

  test "strips credential whitespace before validation" do
    item = BybitItem.create!(family: @family, name: "Whitespace Bybit", api_key: " key \n", api_secret: " secret \n")

    assert_equal "key", item.api_key
    assert_equal "secret", item.api_secret
  end

  test "rebuilds an RSA private key pasted into a single-line field" do
    pem = OpenSSL::PKey::RSA.generate(2048).private_to_pem
    item = BybitItem.create!(family: @family, name: "RSA Bybit", api_key: "key", api_secret: " #{pem.tr("\n", " ")} ")

    assert_equal pem.strip, item.api_secret
    assert_nothing_raised { OpenSSL::PKey::RSA.new(item.api_secret) }
  end

  test "rejects whitespace-only credentials and unknown regions" do
    item = BybitItem.new(family: @family, name: "Blank Bybit", api_key: "   ", api_secret: "\n", region: "moon")

    assert_not item.valid?
    assert_includes item.errors[:api_key], "can't be blank"
    assert_includes item.errors[:api_secret], "can't be blank"
    assert item.errors[:region].any?
  end

  test "credentials_configured rejects whitespace-only values" do
    @item.update_columns(api_key: "   ", api_secret: "secret")

    assert_not @item.reload.credentials_configured?
  end

  test "the provider client calls the item's region" do
    @item.update!(region: "eu")

    assert_equal "eu", @item.bybit_provider.region
  end

  test "has no provider client without credentials" do
    @item.update_columns(api_secret: "")

    assert_nil @item.reload.bybit_provider
  end

  test "is a provider kit connection" do
    assert_equal "bybit", @item.provider_key
    assert_equal @item.bybit_accounts.to_a, @item.provider_accounts.to_a
  end

  test "combined account ids are scoped by item" do
    other_item = BybitItem.create!(family: @family, name: "Other Bybit", api_key: "other_key", api_secret: "other_secret")

    @item.bybit_accounts.create!(name: "Main", account_id: "combined", account_type: "combined", currency: "USD")
    other = other_item.bybit_accounts.create!(name: "Other", account_id: "combined", account_type: "combined", currency: "USD")

    assert other.persisted?
  end

  test "unlink_all! removes the links and detaches holdings" do
    account = accounts(:crypto)
    bybit_account = @item.bybit_accounts.create!(name: "Bybit", account_id: "combined", account_type: "combined", currency: "USD")
    link = AccountProvider.create!(account: account, provider: bybit_account)

    @item.unlink_all!

    assert_not AccountProvider.exists?(link.id)
  end

  test "sync status summary counts linked and unlinked accounts" do
    assert_equal I18n.t("bybit_items.bybit_item.sync_status.no_accounts"), @item.sync_status_summary

    @item.bybit_accounts.create!(name: "Bybit", account_id: "combined", account_type: "combined", currency: "USD")

    assert_equal I18n.t("bybit_items.bybit_item.sync_status.partial_sync", linked_count: 0, unlinked_count: 1), @item.sync_status_summary
  end

  test "encrypts credentials when active record encryption is configured" do
    skip "Encryption not configured" unless BybitItem.encryption_ready?

    quoted_id = BybitItem.connection.quote(@item.id)
    raw = BybitItem.connection.select_one("SELECT api_key, api_secret FROM bybit_items WHERE id = #{quoted_id}")
    assert_not_equal "test_key", raw["api_key"]
    assert_not_equal "test_secret", raw["api_secret"]
  end
end
