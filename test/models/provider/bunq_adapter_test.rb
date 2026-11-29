require "test_helper"

class Provider::BunqAdapterTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = BunqItem.create!(
      family: @family, name: "bunq", api_key: "sandbox_key",
      api_base_url: Provider::Bunq::SANDBOX_BASE_URL
    )
  end

  test "builds a client bound to the family's connection" do
    provider = Provider::BunqAdapter.build_provider(family: @family)

    assert_instance_of Provider::Bunq, provider
    assert_equal @item, provider.item
    assert_equal Provider::Bunq::SANDBOX_BASE_URL, provider.base_url
  end

  test "returns nil when the family has no usable credentials" do
    @item.update!(api_key: nil)

    assert_nil Provider::BunqAdapter.build_provider(family: @family)
    assert_nil Provider::BunqAdapter.build_provider(family: nil)
  end

  test "points the provider card at the setup flows" do
    config = Provider::BunqAdapter.connection_configs(family: @family).sole

    assert_equal "bunq", config[:key]
    assert config[:can_connect]
    assert_match %r{/bunq_items/select_accounts}, config[:new_account_path].call("Depository", nil)
    assert_match %r{/bunq_items/select_existing_account}, config[:existing_account_path].call("account-id")
  end

  test "offers no card to a family that cannot connect" do
    @family.stubs(:can_connect_bunq?).returns(false)

    assert_empty Provider::BunqAdapter.connection_configs(family: @family)
  end

  test "exposes the provider name and supported account types" do
    adapter = Provider::BunqAdapter.new(bunq_accounts(:one))

    assert_equal "bunq", adapter.provider_name
    assert_equal %w[Depository], Provider::BunqAdapter.supported_account_types
    assert_equal "bunq.com", adapter.institution_domain
  end
end
