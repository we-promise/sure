require "test_helper"

class SimplefinEntry::DividendIncomeTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Synthetic investment", balance: 100,
      cash_balance: 100, currency: "USD", accountable: Investment.new)
    item = SimplefinItem.create!(family: @family, name: "Synthetic provider",
      access_url: "https://example.com/synthetic")
    @provider_account = SimplefinAccount.create!(simplefin_item: item, account: @account,
      name: "Synthetic investment", account_id: "synthetic-dividends", account_type: "investment",
      currency: "USD", current_balance: 100, available_balance: 100,
      org_data: { name: "Fidelity Investments" })
  end

  [ nil, "Synthetic Fund" ].each do |payee|
    test "reimport replaces an unlocked heuristic fee with a dividend with payee #{payee.inspect}" do
      [ "10", "-10" ].each_with_index do |raw, index|
        payload = { id: "reimport-#{index}", amount: raw, currency: "USD",
                    description: "ADVISORY FEE", posted: Date.current.to_s }
        SimplefinEntry::Processor.new(payload, simplefin_account: @provider_account).process
        entry = @account.entries.find_by!(external_id: "simplefin_reimport-#{index}", source: "simplefin")
        assert_equal "Fee", entry.transaction.investment_activity_label
        assert_not entry.protected_from_sync?
        assert_not entry.transaction.locked?(:investment_activity_label)

        payload[:description] = "DIVIDEND RECEIVED SYNTHETIC FUND"
        payload[:payee] = payee if payee
        SimplefinEntry::Processor.new(payload, simplefin_account: @provider_account).process
        assert_equal "Dividend", entry.reload.transaction.investment_activity_label
        assert_equal(-BigDecimal(raw), entry.amount)
        assert_equal(index.zero? ? BigDecimal("10") : BigDecimal("0"),
          InvestmentStatement.new(@family, user: nil).total_dividends)
      end
    end
  end

  [ :user_modified, :import_locked, :excluded, :label_lock ].each do |protection|
    test "dividend reimport preserves a #{protection} label and protected financial fields" do
      payload = { id: "protected", amount: "10", currency: "USD",
                  description: "ADVISORY FEE", posted: Date.current.to_s }
      SimplefinEntry::Processor.new(payload, simplefin_account: @provider_account).process
      entry = @account.entries.find_by!(external_id: "simplefin_protected", source: "simplefin")
      entry.transaction.update!(investment_activity_label: "Interest")
      if protection == :label_lock
        entry.transaction.lock_attr!(:investment_activity_label)
        entry.lock_attr!(:name)
        entry.lock_attr!(:amount)
      else
        entry.update!(protection => true)
      end
      before = entry.attributes.slice("name", "amount", "currency", "date")
      SimplefinEntry::Processor.new(payload.merge(amount: "20", description: "DIVIDEND RECEIVED NEW FUND"),
        simplefin_account: @provider_account).process
      assert_equal "Interest", entry.reload.transaction.investment_activity_label
      assert_equal before, entry.attributes.slice("name", "amount", "currency", "date")
    end
  end

  test "dividend reimport preserves a deliberately blank locked label" do
    payload = { id: "blank-label", amount: "10", currency: "USD",
                description: "ADVISORY FEE", posted: Date.current.to_s }
    SimplefinEntry::Processor.new(payload, simplefin_account: @provider_account).process
    entry = @account.entries.find_by!(external_id: "simplefin_blank-label", source: "simplefin")
    entry.transaction.update!(investment_activity_label: nil)
    entry.transaction.lock_attr!(:investment_activity_label)
    SimplefinEntry::Processor.new(payload.merge(description: "DIVIDEND RECEIVED FUND"),
      simplefin_account: @provider_account).process
    assert_nil entry.reload.transaction.investment_activity_label
  end

  test "a user rule label survives dividend reimport without an attribute lock" do
    payload = { id: "rule-label", amount: "10", currency: "USD",
                description: "ADVISORY FEE", posted: Date.current.to_s }
    SimplefinEntry::Processor.new(payload, simplefin_account: @provider_account).process
    entry = @account.entries.find_by!(external_id: "simplefin_rule-label", source: "simplefin")
    entry.transaction.enrich_attribute(:investment_activity_label, "Interest", source: "rule")
    SimplefinEntry::Processor.new(payload.merge(description: "DIVIDEND RECEIVED FUND"),
      simplefin_account: @provider_account).process
    assert_equal "Interest", entry.reload.transaction.investment_activity_label
  end

  test "a locked amount does not prevent correction of an unlocked heuristic label" do
    payload = { id: "amount-lock", amount: "10", currency: "USD",
                description: "ADVISORY FEE", posted: Date.current.to_s }
    SimplefinEntry::Processor.new(payload, simplefin_account: @provider_account).process
    entry = @account.entries.find_by!(external_id: "simplefin_amount-lock", source: "simplefin")
    entry.lock_attr!(:amount)
    SimplefinEntry::Processor.new(payload.merge(amount: "20", currency: "EUR", description: "DIVIDEND RECEIVED FUND"),
      simplefin_account: @provider_account).process
    assert_equal BigDecimal("-10"), entry.reload.amount
    assert_equal "USD", entry.currency
    assert_equal "Dividend", entry.transaction.investment_activity_label
  end

  test "other providers retain the shared adapters fill blank label contract" do
    adapter = Account::ProviderImportAdapter.new(@account)
    attributes = { external_id: "other-provider", source: "plaid", amount: -10, currency: "USD",
                   date: Date.current, name: "Fund", investment_activity_label: "Fee" }
    entry = adapter.import_transaction(**attributes)
    adapter.import_transaction(**attributes.merge(investment_activity_label: "Dividend"))
    assert_equal "Fee", entry.reload.transaction.investment_activity_label
    entry.transaction.update!(investment_activity_label: nil)
    entry.transaction.lock_attr!(:investment_activity_label)
    adapter.import_transaction(**attributes.merge(investment_activity_label: "Dividend"))
    assert_nil entry.reload.transaction.investment_activity_label
  end

  # Synthetic cancellation pairs exercise reporting; they are not provider evidence.
  [ nil, "Synthetic Fund" ].each do |payee|
    test "dividends with payee #{payee.inspect} retain signed cancellation totals" do
      [ "10", "-10" ].each_with_index do |raw, index|
        payload = { id: "dividend-#{index}", amount: raw, currency: "USD",
                    description: "DIVIDEND RECEIVED SYNTHETIC FUND", posted: Date.current.to_s }
        payload[:payee] = payee if payee
        SimplefinEntry::Processor.new(payload, simplefin_account: @provider_account).process
        entry = @account.entries.find_by!(source: "simplefin", external_id: "simplefin_dividend-#{index}")
        assert_equal(-BigDecimal(raw), entry.amount)
        assert_equal "Dividend", entry.transaction.investment_activity_label
        assert_equal(index.zero? ? BigDecimal("10") : BigDecimal("0"),
          InvestmentStatement.new(@family, user: nil).total_dividends)
      end
    end
  end
end
