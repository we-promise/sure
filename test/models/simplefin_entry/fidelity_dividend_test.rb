require "test_helper"

class SimplefinEntry::FidelityDividendTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @simplefin_account = SimplefinAccount.create!(
      simplefin_item: SimplefinItem.create!(family: @account.family, name: "Synthetic bank", access_url: "https://example.com/access_token"), account_id: "synthetic_dividend_account",
      name: "Synthetic account", account_type: "checking", currency: "USD",
      current_balance: 1000, available_balance: 1000,
      org_data: { name: "Fidelity Investments", url: "https://www.fidelity.com" }, account: @account
    )
  end

  test "snapshot replacement clears stale markers and FX but retains unrelated metadata" do
    entry = process("transition", "-1", "DIVIDEND RECEIVED SECURITY")
    entry.transaction.update!(extra: entry.transaction.extra.deep_merge(
      "simplefin" => { "fx_from" => "EUR", "fx_date" => "2000-01-01" },
      "unrelated" => { "keep" => true }, "exchange_rate" => "1.1"
    ))
    [ { domain: "example.com" }, "malformed" ].each do |org|
      @simplefin_account.update!(org_data: org)
      process("transition", "-1", "DIVIDEND RECEIVED SECURITY")
      entry.reload
      assert_equal BigDecimal("1"), entry.amount
      assert_equal({ "pending" => false, "description" => "DIVIDEND RECEIVED SECURITY" }, entry.transaction.extra.fetch("simplefin"))
      assert_equal({ "keep" => true }, entry.transaction.extra.fetch("unrelated"))
      assert_equal "1.1", entry.transaction.extra.fetch("exchange_rate")
    end
  end

  test "protected financial fields survive snapshots" do
    [ :user_modified, :import_locked, :excluded ].each do |flag|
      entry = process("protected_#{flag}", "10", "DIVIDEND RECEIVED SECURITY")
      entry.update!(flag => true)
      before = entry.attributes.slice("amount", "currency", "date", "name")
      process("protected_#{flag}", "20", "DIVIDEND RECEIVED NEW SECURITY", currency: "EUR")
      assert_equal before, entry.reload.attributes.slice("amount", "currency", "date", "name")
    end
  end

  test "user modified and attribute locked non Fidelity names keep their original source fields" do
    @simplefin_account.update!(org_data: { domain: "example.com" })
    [ :user_modified, :name_lock ].each do |protection|
      id = "name_#{protection}"
      entry = process(id, "-1", "Coffee", payee: "Old Payee", memo: "Original memo")
      protection == :name_lock ? entry.lock_attr!(:name) : entry.update!(user_modified: true)
      process(id, "-1", "Changed", payee: "New Payee", memo: "Changed")
      entry.reload
      assert_equal "Old Payee - Coffee", entry.name
      assert_equal({ "payee" => "Old Payee", "description" => "Coffee", "memo" => "Original memo" },
        entry.transaction.extra.fetch("simplefin").slice("payee", "description", "memo"))
      assert_not entry.transaction.extra.fetch("simplefin").key?("amount_normalization")
    end
  end

  test "protected names do not gain name source fields their stored row lacked" do
    @simplefin_account.update!(org_data: { domain: "example.com" })
    [ :user_modified, :name_lock ].each do |protection|
      id = "absent_sources_#{protection}"
      entry = process(id, "-1", "Coffee")
      protection == :name_lock ? entry.lock_attr!(:name) : entry.update!(user_modified: true)
      process(id, "-1", "Coffee shop", payee: "New Payee", memo: "New memo")
      entry.reload
      assert_equal "Coffee", entry.name
      assert_equal({ "description" => "Coffee" },
        entry.transaction.extra.fetch("simplefin").slice("payee", "description", "memo"))
    end
  end

  private
    def process(id, raw, description, **attributes)
      SimplefinEntry::Processor.new(
        { id: id, amount: raw, currency: "USD", posted: Date.current.to_s, description: description }.merge(attributes),
        simplefin_account: @simplefin_account
      ).process
      @account.entries.find_by!(external_id: "simplefin_#{id}", source: "simplefin")
    end
end
