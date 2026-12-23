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
