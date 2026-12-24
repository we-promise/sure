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
  test_institution_metadata_interface

  test "is listed as an alpha Australian bank provider" do
    metadata = Provider::OpenfeedAdapter.metadata_declaration

    assert_equal "AU", metadata[:region]
    assert_equal :alpha, metadata[:maturity]
  end

  test "supports the account types openfeed reports" do
    assert_equal %w[Depository CreditCard Loan], Provider::OpenfeedAdapter.supported_account_types
  end

  test "names the bank and the connection behind an account" do
    @openfeed_account.update!(institution_metadata: { "name" => "ANZ" })

    assert_equal "ANZ", @adapter.institution_name
    assert_equal openfeed_items(:one), @adapter.item
  end
end
