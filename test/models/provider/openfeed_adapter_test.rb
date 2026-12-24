require "test_helper"

class Provider::OpenfeedAdapterTest < ActiveSupport::TestCase
  include ProviderAdapterTestInterface

  setup do
    @openfeed_account = openfeed_accounts(:everyday)
    @adapter = Provider::OpenfeedAdapter.new(@openfeed_account, account: accounts(:depository))
  end

  def adapter
    @adapter
  end

  test_provider_adapter_interface
  test_syncable_interface
  test_institution_metadata_interface

  test "is listed as an alpha Australian bank provider" do
    metadata = Provider::OpenfeedAdapter.metadata_declaration

    assert_equal "AU", metadata[:region]
    assert_equal :alpha, metadata[:maturity]
  end

  test "its settings panel is one connection form" do
    assert_equal :single, Provider::OpenfeedAdapter.panel_declaration[:shape]
  end

  test "supports the account types openfeed reports" do
    assert_equal %w[Depository CreditCard Loan], Provider::OpenfeedAdapter.supported_account_types
  end

  test "is offered for a new account once a connection is signed in" do
    config = Provider::OpenfeedAdapter.connection_configs(family: families(:dylan_family)).sole

    assert_equal [ "openfeed", "openfeed" ], config.values_at(:key, :name)
    assert_equal "/openfeed_items/select_accounts?accountable_type=Loan", config[:new_account_path].call("Loan", nil)
    assert_equal "/openfeed_items/select_existing_account?account_id=1", config[:existing_account_path].call(1)
  end

  test "is not offered while the only connection is not signed in" do
    openfeed_items(:one).update!(grant_id: nil)

    assert_empty Provider::OpenfeedAdapter.connection_configs(family: families(:dylan_family))
    assert_empty Provider::OpenfeedAdapter.connection_configs(family: families(:empty))
  end

  test "names the bank and the connection behind an account" do
    @openfeed_account.update!(institution_metadata: { "name" => "ANZ" })

    assert_equal "ANZ", @adapter.institution_name
    assert_equal openfeed_items(:one), @adapter.item
  end

  test "builds no provider without a signed-in connection" do
    assert_nil Provider::OpenfeedAdapter.build_provider(family: nil)
    assert_nil Provider::OpenfeedAdapter.build_provider(family: families(:empty))
  end

  test "builds the family's provider from its signed-in connection" do
    openfeed_items(:one).update!(OpenfeedTestHelper.keys)
    families(:empty).openfeed_items.create!(name: "openfeed")

    assert_instance_of Provider::Openfeed, Provider::OpenfeedAdapter.build_provider(family: families(:dylan_family))
    assert_nil Provider::OpenfeedAdapter.build_provider(family: families(:empty))
  end
end
