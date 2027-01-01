# frozen_string_literal: true

require "test_helper"

class OpenBankingIoAccountTest < ActiveSupport::TestCase
  include OpenBankingIoConnection

  setup do
    @account = create_open_banking_io_item.open_banking_io_accounts.build(account_id: "a1")
  end

  test "takes the booked balance first, then the next best the bank reports" do
    {
      { "ITAV" => "90", "CLBD" => "80", "ITBD" => "70" } => 70,
      { "ITAV" => "90", "CLBD" => "80" } => 80,
      { "ITAV" => "90", "ITBD" => nil } => 90,
      { "ITAV" => "90", "ITBD" => "0" } => 0,
      { "INFO" => "60", "OTHR" => "50" } => 50,
      { "NEW1" => "40" } => 40
    }.each do |balances, expected|
      snapshot(balances: balances.map { |type, amount| { "type" => type, "amount" => amount } })
      assert_equal expected, @account.current_balance, balances.inspect
    end
  end

  test "keeps the last balance when the bank reports none" do
    snapshot
    snapshot(balances: [])

    assert_equal 100.5, @account.current_balance
  end

  test "the credit left is never a credit card's balance, whatever the bank calls the account" do
    snapshot(type: "CACC", balances: [ { "type" => "ITAV", "amount" => "4500" } ])
    assert_equal [ nil, 4500 ], [ @account.reported_balance_for("CreditCard"), @account.reported_balance_for("Depository") ]

    snapshot(type: "CACC", balances: [ { "type" => "ITAV", "amount" => "4500" }, { "type" => "OTHR", "amount" => "-120" } ])
    assert_equal 120, @account.reported_balance_for("CreditCard")
  end

  test "a balance is from the day the bank gave it" do
    travel_to Time.utc(2026, 5, 10, 12) do
      { "2026-05-04T10:00:00Z" => Date.new(2026, 5, 4), "2026-05-11T10:00:00Z" => Date.new(2026, 5, 10), nil => Date.new(2026, 5, 10) }.each do |captured_at, date|
        snapshot(balances: [ { "type" => "ITBD", "amount" => "1", "captured_at" => captured_at } ])
        assert_equal date, @account.balance_date
      end
    end
  end

  test "starts in euro without a currency, and keeps the one it has" do
    snapshot(currency: nil)
    assert_equal "EUR", @account.currency

    snapshot(currency: "HUF")
    snapshot(currency: nil)
    assert_equal "HUF", @account.currency
  end

  test "a debt is an amount owed whichever way the bank signs it" do
    snapshot(type: "CARD", balances: [ { "type" => "ITBD", "amount" => "-250.00" } ])

    assert_equal [ 250, 250, -250 ], %w[CreditCard Loan Depository].map { |type| @account.balance_for(type) }
    assert_equal({ balance: 250, accountable_attributes: { subtype: "credit_card" } }, @account.new_account_attributes("CreditCard", {}))
  end

  test "suggests a type only for the account types it knows" do
    assert_equal [ [ "Depository", "savings" ], [ "Loan", nil ], [ nil, nil ], [ nil, nil ] ], [ "SVGS", "LOAN", "OTHR", nil ].map { |type|
      snapshot(type: type)
      [ @account.suggested_account_type, @account.suggested_subtype ]
    }
  end

  private
    def snapshot(**overrides)
      @account.upsert_open_banking_io_snapshot!(open_banking_io_account_data("a1", **overrides))
    end
end
