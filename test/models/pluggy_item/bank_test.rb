require "test_helper"

class PluggyItem::BankTest < ActiveSupport::TestCase
  test "reads the bank code at the start of a transfer number" do
    assert_equal "341", PluggyItem::Bank.code_for("bankData" => { "transferNumber" => "341/0001/12345-6" })
    assert_equal "001", PluggyItem::Bank.code_for("bankData" => { "transferNumber" => "1/1234/5678-9" }), "codes are padded to three digits"
  end

  test "an account without a transfer number has no code" do
    assert_nil PluggyItem::Bank.code_for("type" => "CREDIT")
    assert_nil PluggyItem::Bank.code_for("bankData" => { "transferNumber" => nil })
    assert_nil PluggyItem::Bank.code_for("bankData" => { "transferNumber" => "0001/12345-6" })
    assert_nil PluggyItem::Bank.code_for(nil)
  end

  test "takes the first account whose code is listed" do
    accounts = [
      { "bankData" => { "transferNumber" => "999/0001/1-1" } },
      { "type" => "CREDIT" },
      { "bankData" => { "transferNumber" => "323/0001/2-2" } }
    ]

    assert_equal(
      { institution_name: "Mercado Pago", institution_url: "https://mercadopago.com.br", institution_domain: "mercadopago.com.br", institution_color: nil },
      PluggyItem::Bank.institution_attributes_for(accounts)
    )
  end

  test "names no bank when no code is listed" do
    assert_nil PluggyItem::Bank.institution_attributes_for([ { "bankData" => { "transferNumber" => "999/0001/1-1" } }, { "type" => "CREDIT" } ])
    assert_nil PluggyItem::Bank.institution_attributes_for([])
  end

  test "a listed bank's icon is its Pluggy connector's" do
    assert_equal "https://cdn.pluggy.ai/assets/connector-icons/601.svg", PluggyItem::Bank.icon_url_for("itau.com.br")
  end

  test "no icon for a bank Pluggy has none for, an unlisted domain or none" do
    assert_nil PluggyItem::Bank.icon_url_for("inter.co")
    assert_nil PluggyItem::Bank.icon_url_for("bank.example")
    assert_nil PluggyItem::Bank.icon_url_for(nil)
  end

  test "every listed code has three digits, a name, a bare domain and an optional connector id" do
    PluggyItem::Bank::BANKS.each do |code, (name, domain, connector_id)|
      assert_match(/\A\d{3}\z/, code)
      assert name.present?, code
      assert_match(Account::LogoFetcher::DOMAIN_FORMAT, domain, code)
      assert connector_id.nil? || connector_id.is_a?(Integer), code
    end
    domains = PluggyItem::Bank::BANKS.values.map(&:second)
    assert_equal domains.uniq, domains, "a domain names one bank, so its icon is unambiguous"
  end
end
