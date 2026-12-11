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

    assert configs.any? { |config| config[:key].start_with?("pluggy") }
  end

  test "a new account gets one Pluggy entry, and each connection one entry for linking an existing account" do
    family = families(:dylan_family)
    family.stubs(:can_connect_pluggy?).returns(true)
    second = family.pluggy_items.create!(name: "C6", client_id: "c", client_secret: "s", pluggy_item_id: "item-2")

    configs = I18n.with_locale(:"pt-BR") { Provider::PluggyAdapter.connection_configs(family: family) }

    new_account_configs = configs.select { |config| config[:new_account_path] }
    assert_equal [ "pluggy" ], new_account_configs.map { |config| config[:key] }
    assert_not_includes new_account_configs.first[:new_account_path].call("Depository", "/accounts"), "pluggy_item_id"
    assert_nil new_account_configs.first[:existing_account_path]

    existing_account_configs = configs.select { |config| config[:existing_account_path] }
    assert_equal [ "pluggy_#{pluggy_items(:one).id}", "pluggy_#{second.id}" ].sort, existing_account_configs.map { |config| config[:key] }.sort
    config = existing_account_configs.find { |c| c[:key] == "pluggy_#{second.id}" }
    assert_equal "Conectar via C6", config[:description]
    assert_includes config[:existing_account_path].call("acc-1"), "pluggy_item_id=#{second.id}"
  end

  test "a family without a connection gets one generic entry" do
    family = families(:empty)
    family.stubs(:can_connect_pluggy?).returns(true)

    configs = I18n.with_locale(:"pt-BR") { Provider::PluggyAdapter.connection_configs(family: family) }

    assert_equal [ "pluggy" ], configs.map { |config| config[:key] }
    assert_equal "Conectar à sua conta da Pluggy", configs.first[:description]
    assert_includes configs.first[:existing_account_path].call("acc-1"), "account_id=acc-1"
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
