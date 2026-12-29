# frozen_string_literal: true

require "test_helper"

# The flow matches the provider's account ids against the column the provider
# account class declares. Lunch Flow stores its id in `account_id`; these tests
# declare another string column in its place, holding the id the API reports,
# so a flow that still reads `account_id` sees a different value.
class ProviderItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    @item = lunchflow_items(:one)
    @item.lunchflow_accounts.destroy_all
    @flow = LunchflowItem::AccountFlow.new(family: @item.family, item: @item)
    LunchflowAccount.stubs(:external_id_column).returns(:account_type)
  end

  test "accounts default to the account_id column" do
    LunchflowAccount.unstub(:external_id_column)

    assert_equal :account_id, LunchflowAccount.external_id_column
    assert_equal :account_id, MercuryAccount.external_id_column
  end

  test "selection leaves out an account already linked under the declared column" do
    linked = @item.lunchflow_accounts.create!(account_type: "api-linked", account_id: "stored-elsewhere", name: "Linked", currency: "USD")
    AccountProvider.create!(account: @item.family.accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Depository.new), provider: linked)
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns(
      [ { id: "api-linked", name: "Linked", currency: "USD" }, { id: "api-free", name: "Free", currency: "USD" } ]
    )

    offered = with_memory_cache do
      @flow.select_accounts_result(accountable_type: "Depository").available_accounts.map { |account| account[:id] }
    end

    assert_equal [ "api-free" ], offered
  end

  test "setup recognises an unchanged account stored under the declared column" do
    payload = { "id" => "api-stored", "name" => "Stored", "currency" => "USD" }
    @item.lunchflow_accounts.create!(account_type: "api-stored", account_id: "stored-elsewhere", name: "Stored", currency: "USD", raw_payload: payload)
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ payload ])
    LunchflowItem::AccountFlow.any_instance.expects(:upsert_provider_account!).never

    assert_nil @flow.import_accounts_from_api
  end

  test "a provider error is shown as a translated message" do
    stub_provider_error("synthetic response body", :server_error)

    messages = provider_error_messages

    assert_equal %i[preload select select_existing link link_existing setup], messages.keys
    messages.each do |site, message|
      assert_not_includes message, "synthetic response body", site
      assert_includes message, I18n.t("provider_items.provider_errors.unavailable"), site
    end
  end

  test "each kind of provider error has its own message" do
    { unauthorized: :unauthorized, access_forbidden: :access_forbidden, rate_limited: :rate_limited, bad_request: :unavailable, unknown: :unavailable }.each do |error_type, key|
      stub_provider_error("synthetic response body", error_type)

      provider_error_messages.each do |site, message|
        assert_includes message, I18n.t("provider_items.provider_errors.#{key}"), "#{error_type} in #{site}"
      end
    end
    assert_equal 4, I18n.t("provider_items.provider_errors").values.uniq.size
  end

  test "an error that names its kind in failure_code gets that kind's message" do
    flow = MonobankItem::AccountFlow.new(family: @item.family, item: monobank_items(:one))
    MonobankItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(
      Provider::Monobank::RateLimitError.new("synthetic response body", failure_code: :rate_limited)
    )

    assert_equal I18n.t("provider_items.provider_errors.rate_limited"), with_memory_cache { flow.preload_payload[:error_message] }
  end

  test "provider error messages exist in German" do
    en = I18n.t("provider_items.provider_errors", locale: :en)
    de = I18n.t("provider_items.provider_errors", locale: :de, fallback: false, default: {})

    assert_equal en.keys.sort, de.keys.sort
    assert_empty en.values & de.values
  end

  private
    def stub_provider_error(message, error_type)
      LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(Provider::Lunchflow::LunchflowError.new(message, error_type))
    end

    # What the user is told by each request that lists the provider's accounts.
    def provider_error_messages
      account = @item.family.accounts.create!(name: "Existing", balance: 0, currency: "USD", accountable: Depository.new)

      with_memory_cache do
        {
          preload: @flow.preload_payload[:error_message],
          select: @flow.select_accounts_result(accountable_type: "Depository").message,
          select_existing: @flow.select_existing_account_result(account: account).message,
          link: @flow.link_new_accounts_result(account_ids: [ "any" ], accountable_type: "Depository").message,
          link_existing: @flow.link_existing_account_result(account: account, provider_account_id: "any").message,
          setup: @flow.import_accounts_with_user_facing_error
        }
      end
    end

    def with_memory_cache
      original = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original
    end
end
