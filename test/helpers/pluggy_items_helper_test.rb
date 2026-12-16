require "test_helper"

class PluggyItemsHelperTest < ActionView::TestCase
  test "the setup wizard starts a bank account on the subtype Pluggy names, else checking" do
    item = pluggy_items(:one)
    savings = item.pluggy_accounts.create!(account_id: "poupanca-1", name: "Poupança", currency: "BRL", account_type: "BANK",
                                           raw_payload: { "type" => "BANK", "subtype" => "SAVINGS_ACCOUNT" })
    unnamed = item.pluggy_accounts.create!(account_id: "conta-1", name: "Conta", currency: "BRL", account_type: "BANK", raw_payload: { "type" => "BANK" })
    card = item.pluggy_accounts.create!(account_id: "cartao-1", name: "Cartão", currency: "BRL", account_type: "CREDIT")

    defaults = pluggy_account_setup_defaults([ savings, unnamed, card ])

    assert_equal({ account_type: "Depository", depository_subtype: "savings" }, defaults[savings.id])
    assert_equal({ account_type: "Depository", depository_subtype: "checking" }, defaults[unnamed.id])
    assert_equal({ account_type: "CreditCard", depository_subtype: "" }, defaults[card.id])
  end

  test "money a bank account reserves starts as savings" do
    reserved = pluggy_items(:one).pluggy_accounts.create!(account_id: "reserved-res-1", name: "Cofrinho", currency: "BRL", account_type: "BANK",
                                                          raw_payload: { "type" => "BANK", "subtype" => "RESERVED_BALANCE" })

    assert_equal({ account_type: "Depository", depository_subtype: "savings" }, pluggy_account_setup_defaults([ reserved ])[reserved.id])
  end
end
