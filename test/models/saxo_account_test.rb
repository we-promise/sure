require "test_helper"

class SaxoAccountTest < ActiveSupport::TestCase
  setup do
    @item = families(:dylan_family).saxo_items.create!
    @source = @item.saxo_accounts.create!(account_id: "123", name: "PEA", currency: "EUR", account_type: "PEA")
  end

  test "PEA and PEA-PME map to the PEA subtype" do
    assert_equal "pea", @source.subtype
    @source.account_type = "PEA_PME"
    assert_equal "pea", @source.subtype
    @source.account_type = "None"
    assert_equal "brokerage", @source.subtype
  end

  test "attributes come from Saxo's account payload" do
    raw = { "AccountId" => "9", "Currency" => "USD", "AccountSubType" => "PEA", "CreationDate" => "2020-03-04T00:00:00Z" }

    assert_equal({ name: "Saxo 9", currency: "USD", account_type: "PEA", raw_payload: raw, opening_date: Date.new(2020, 3, 4) },
      SaxoAccount.attributes_for(raw))
    assert_equal "Main", SaxoAccount.name_for(raw.merge("DisplayName" => "Main"))
  end
end
