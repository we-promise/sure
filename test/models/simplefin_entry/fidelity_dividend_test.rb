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

  # Public reports: #3302 comments 7212190190, 7226979520 and 7228622881.
  # All amounts, IDs and rows here are synthetic, not raw provider fixtures.
  test "security name words are not dividend transaction qualifiers" do
    [ "TAX-FREE BOND FUND", "TAX-EXEMPT MONEY MARKET", "TOTAL RETURN BOND FUND",
      "TOTAL-RETURN FUND", "STRATEGIC REAL RETURN FUND" ].each_with_index do |security, index|
      [ "-1", "1" ].each_with_index do |raw, sign|
        entry = process("fund_#{index}_#{sign}", raw, "DIVIDEND RECEIVED FIDELITY #{security}")
        assert_equal BigDecimal("-1"), entry.amount
        assert_equal "dividend", entry.transaction.extra.dig("simplefin", "amount_normalization")
      end
    end
  end

  test "terminal return security phrases remain dividends with or without cash suffix" do
    [ "STRATEGIC REAL RETURN", "TOTAL RETURN", "TOTAL-RETURN", "REAL   RETURN" ].each_with_index do |security, index|
      [ "", " (CASH)" ].each_with_index do |suffix, ending|
        [ "-1", "1" ].each_with_index do |raw, sign|
          entry = process("terminal_#{index}_#{ending}_#{sign}", raw, "DIVIDEND RECEIVED FIDELITY #{security}#{suffix}")
          assert_equal BigDecimal("-1"), entry.amount
          assert_equal "dividend", entry.transaction.extra.dig("simplefin", "amount_normalization")
        end
      end
    end
  end

  test "tax withholding and reversed or returned dividends use upstream signs" do
    [ "DIVIDEND TAX", "DIVIDEND WITHHOLDING", "DIVIDEND RECEIVED TAX",
      "DIVIDEND RECEIVED TAXES", "DIVIDEND RECEIVED SECURITY TAX WITHHELD",
      "DIVIDEND RECEIVED SECURITY NRA WITHHELD", "DIVIDEND RECEIVED WITHHOLDING",
      "DIVIDEND RECEIVED RETURN OF CAPITAL", "DIVIDEND RECEIVED SECURITY REVERSAL",
      "DIVIDEND RECEIVED SECURITY REFUND", "DIVIDEND RECEIVED SECURITY RETURN (CASH)",
      "DIVIDEND RECEIVED SECURITY RETURNED (CASH)",
      "DIVIDEND RECEIVED FIDELITY STRATEGIC REAL RETURN FUND RETURN (CASH)",
      "DIVIDEND RECEIVED FIDELITY TOTAL RETURN FUND RETURNED (CASH)",
      "DIVIDEND RECEIVED FIDELITY STRATEGIC REAL RETURN REVERSAL",
      "DIVIDEND RECEIVED FIDELITY TOTAL RETURN REFUND" ].each_with_index do |description, index|
      [ "-1", "1" ].each_with_index do |raw, sign|
        entry = process("qualifier_#{index}_#{sign}", raw, description)
        assert_equal(-BigDecimal(raw), entry.amount)
        assert_nil entry.transaction.extra.dig("simplefin", "amount_normalization")
      end
    end
  end

  test "unsupported actions merchant text and malformed descriptions are not signed" do
    [ "DIRECT DEBIT", "DIRECT DEPOSIT", "EFT PAID", "CHECK RECEIVED", "CHECK PAID",
      "CASH ADVANCE", "INTEREST FULLY PAID", "ADJUST FEE CHARGED ATM FEE REBATE",
      "PAYMENT MADE BY ACCOUNT ENDING IN:0000", "FEE CHARGED", "DIVIDEND PAYMENT",
      "REINVESTMENT SECURITY", "DIVIDEND REINVESTMENT", "PURCHASE INTO CORE ACCOUNT",
      "REDEMPTION FROM CORE ACCOUNT", "YOU BOUGHT SECURITY", "YOU SOLD SECURITY",
      "CASH CONTRIBUTION CURRENT YEAR", nil, "", [], { action: "DIVIDEND RECEIVED" } ].each_with_index do |description, index|
      [ "-1", "1" ].each_with_index do |raw, sign|
        entry = process("unsupported_#{index}_#{sign}", raw, description,
          payee: "Dividend Finance", memo: "DIVIDEND RECEIVED SECURITY")
        assert_equal(-BigDecimal(raw), entry.amount)
        assert_nil entry.transaction.extra.dig("simplefin", "amount_normalization")
      end
    end
  end

  test "institution selection accepts only exact domains or the absent domain exact name fallback" do
    cases = [
      [ { domain: " FIDELITY.COM ", name: "Other" }, true ],
      [ { "domain" => "www.fidelity.com" }, true ],
      [ { name: " Fidelity Investments ", url: "https://www.fidelity.com" }, true ],
      [ { domain: " ", name: "fidelity investments" }, true ],
      [ { domain: "example.com", name: "Fidelity Investments" }, false ],
      [ { domain: "401k.fidelity.com", name: "Fidelity Investments" }, false ],
      [ { domain: "fidelity.com.example", name: "Fidelity Investments" }, false ],
      [ { domain: "https://fidelity.com", name: "Fidelity Investments" }, false ],
      [ { domain: false, name: "Fidelity Investments" }, false ],
      [ { domain: [], name: "Fidelity Investments" }, false ],
      [ { domain: 123, name: "Fidelity Investments" }, false ],
      [ { name: "Fidelity Investments - NetBenefits" }, false ],
      [ nil, false ], [ [], false ], [ "Fidelity Investments", false ], [ {}, false ]
    ]
    cases.each_with_index do |(org, accepted), index|
      @simplefin_account.update!(org_data: org)
      entry = process("identity_#{index}", "-1", "DIVIDEND RECEIVED SECURITY")
      assert_equal BigDecimal(accepted ? "-1" : "1"), entry.amount
      if accepted
        assert_equal "dividend", entry.transaction.extra.dig("simplefin", "amount_normalization")
      else
        assert_not entry.transaction.extra.fetch("simplefin").key?("amount_normalization")
      end
    end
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

  test "all protected financial fields and applied marker presence survive snapshots" do
    [ :user_modified, :import_locked, :excluded, :both ].each do |flag|
      [ :absent, nil, "old_rule" ].each_with_index do |marker, index|
        id = "protected_#{flag}_#{index}"
        entry = process(id, "-1", "DIVIDEND RECEIVED SECURITY")
        sf = entry.transaction.extra.fetch("simplefin").except("amount_normalization")
        sf["amount_normalization"] = marker unless marker == :absent
        entry.transaction.update!(extra: { "simplefin" => sf, "unrelated" => { "keep" => true } })
        flags = flag == :both ? { user_modified: true, import_locked: true } : { flag => true }
        entry.update!(**flags)
        before = entry.attributes.slice("amount", "currency", "date", "name")
        process(id, "20", "DIVIDEND RECEIVED NEW SECURITY", currency: "EUR", posted: 1.day.ago.to_date.to_s)
        entry.reload
        assert_equal before, entry.attributes.slice("amount", "currency", "date", "name")
        actual = entry.transaction.extra.fetch("simplefin")
        assert_equal marker != :absent, actual.key?("amount_normalization")
        assert_equal({ "amount_normalization" => marker }.except(*(marker == :absent ? [ "amount_normalization" ] : [])), actual.slice("amount_normalization"))
        assert_equal({ "keep" => true }, entry.transaction.extra.fetch("unrelated"))
      end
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
