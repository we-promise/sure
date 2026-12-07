require "test_helper"

class Provider::PluggyAdapterTest < ActiveSupport::TestCase
  test "supports Investment accounts" do
    assert_includes Provider::PluggyAdapter.supported_account_types, "Investment"
  end

  test "factory exposes Pluggy for Investment accounts when enabled" do
    family = families(:dylan_family)
    family.stubs(:can_connect_pluggy?).returns(true)

    configs = Provider::Factory.connection_configs_for_account_type(
      account_type: "Investment",
      family: family
    )

    assert configs.any? { |config| config[:key] == "pluggy" }
  end

  test "an account without institution metadata takes its connection's bank" do
    item = pluggy_items(:one)
    item.update!(institution_name: "Itaú", institution_domain: "itau.com.br", institution_url: "https://www.itau.com.br")
    adapter = Provider::PluggyAdapter.new(pluggy_accounts(:one).tap { |account| account.update!(institution_metadata: {}) })

    assert_equal "Itaú", adapter.institution_name
    assert_equal "itau.com.br", adapter.institution_domain
    assert_equal "https://www.itau.com.br", adapter.institution_url
  end

  test "a Meu Pluggy connection's account takes the connection's name as its bank" do
    item = pluggy_items(:one)
    item.update!(name: "Mercado Pago", institution_name: nil, institution_domain: nil)
    adapter = Provider::PluggyAdapter.new(pluggy_accounts(:one).tap { |account| account.update!(institution_metadata: nil) })

    assert_equal "Mercado Pago", adapter.institution_name
    assert_nil adapter.institution_domain
  end

  test "a Meu Pluggy account shows the icon of the bank its connection's code names" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID, "imageUrl" => "https://cdn.pluggy.ai/assets/connector-icons/200.svg" },
                 institution_name: "Itaú", institution_domain: "itau.com.br")
    adapter = Provider::PluggyAdapter.new(pluggy_accounts(:one).tap { |account| account.update!(institution_metadata: {}) })

    assert_equal "https://cdn.pluggy.ai/assets/connector-icons/601.svg", adapter.logo_url, "never Meu Pluggy's own icon"
  end

  test "a Meu Pluggy account whose bank is unknown shows no icon" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID, "imageUrl" => "https://cdn.pluggy.ai/assets/connector-icons/200.svg" },
                 institution_name: nil, institution_domain: nil)
    adapter = Provider::PluggyAdapter.new(pluggy_accounts(:one).tap { |account| account.update!(institution_metadata: {}) })

    assert_nil adapter.logo_url
  end

  test "a Pluggy Connect account shows its connector's icon, unless the account names its own" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => 601, "imageUrl" => "https://cdn.pluggy.ai/assets/connector-icons/601.svg" })
    account = pluggy_accounts(:one).tap { |pluggy_account| pluggy_account.update!(institution_metadata: {}) }

    assert_equal "https://cdn.pluggy.ai/assets/connector-icons/601.svg", Provider::PluggyAdapter.new(account).logo_url

    account.update!(institution_metadata: { "logo" => "https://bank.example/logo.png" })
    assert_equal "https://bank.example/logo.png", Provider::PluggyAdapter.new(account).logo_url
  end
end
