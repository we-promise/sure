# frozen_string_literal: true

require "test_helper"

# A Pluggy card's balance is the limit in use, which already counts the
# installments of the coming bills. Those come as rows dated in their bill's
# month and are booked as scheduled entries, so the history and the projection
# only add up when the anchor leaves them out.
class PluggyAccount::CardBalanceTest < ActiveSupport::TestCase
  setup do
    @pluggy_account = pluggy_accounts(:one)
    @pluggy_account.update!(account_type: "CREDIT")
    @account = @pluggy_account.pluggy_item.family.accounts.create!(
      name: "Cartão", balance: 0, currency: "BRL", accountable: CreditCard.new
    )
    AccountProvider.create!(account: @account, provider: @pluggy_account)
  end

  test "a paid bill closes at zero and the projection is Pluggy's balance" do
    travel_to Time.zone.local(2026, 6, 15, 12) do
      @pluggy_account.update!(
        current_balance: 160,
        raw_transactions_payload: [
          row("may-purchase", 300, "2026-05-05"),
          row("may-bill-paid", -300, "2026-06-05"),
          row("open-bill", 100, "2026-06-10"),
          row("installment", 50, "2026-07-10", billPostDate: "2026-07-10", billId: "b-jul"),
          row("refund", -20, "2026-07-10", billPostDate: "2026-07-10", billId: "b-jul"),
          # Installment 3 of an older purchase, dated on the purchase but on
          # July's bill: it moves to that bill, two months on.
          row("old-installment", 30, "2026-05-22", installmentNumber: 3, purchaseDate: "2026-05-20", billId: "b-jul")
        ]
      )

      PluggyAccount::Processor.new(@pluggy_account).process
      account = Account.find(@account.id)
      Balance::Materializer.new(account, strategy: :reverse).materialize_balances
      account.reload

      assert_equal BigDecimal("100"), account.balance
      assert_equal BigDecimal("100"), account.valuations.current_anchor.first.entry.amount
      assert_equal BigDecimal("0"), balance_on(account, Date.new(2026, 6, 5))
      assert_equal BigDecimal("300"), balance_on(account, Date.new(2026, 6, 4))
      assert_equal Money.new(160, "BRL"), account.projected_balance_money
    end
  end

  # A later read starts after the day Pluggy dates such an installment on, so
  # it is in no snapshot, while Pluggy's balance still counts it.
  test "an installment moved ahead that a later read does not cover stays off the anchor and in the ledger" do
    travel_to Time.zone.local(2026, 6, 15, 12) do
      old_installment = row("old-installment", 30, "2026-03-22", installmentNumber: 5, purchaseDate: "2026-03-20", billId: "b-jul")
      @pluggy_account.update!(current_balance: 130, raw_transactions_payload: [
        row("march-purchase", 10, "2026-03-25"), row("open-bill", 100, "2026-06-10"), row("july", 5, "2026-07-01", billId: "b-jul"), old_installment
      ])
      PluggyAccount::Processor.new(@pluggy_account).process
      moved = @account.entries.find_by!(external_id: "old-installment")
      assert_equal Date.new(2026, 7, 20), moved.date
      assert_equal "2026-03-22", moved.entryable.extra["pluggy"]["date"]

      @pluggy_account.update!(raw_transactions_payload: [ row("open-bill", 100, "2026-06-10"), row("july", 5, "2026-07-01", billId: "b-jul") ])
      PluggyAccount::Processor.new(@pluggy_account).process

      assert Entry.exists?(moved.id)
      assert_equal BigDecimal("95"), Account.find(@account.id).balance
    end
  end

  # Whatever a read leaves in the ledger dated ahead is still in Pluggy's
  # balance, so it stays off the anchor: a read with no rows, and a read
  # whose first row is on the very day Pluggy dates the installment.
  test "an installment kept after an empty read, or a read that starts on its day, stays off the anchor" do
    travel_to Time.zone.local(2026, 6, 15, 12) do
      old_installment = row("old-installment", 30, "2026-03-22", installmentNumber: 5, purchaseDate: "2026-03-20", billId: "b-jul")
      july = row("july", 5, "2026-07-01", billId: "b-jul")
      first_read = [ row("march-purchase", 10, "2026-03-25"), row("open-bill", 100, "2026-06-10"), july, old_installment ]

      [ [], [ row("same-day", 10, "2026-03-22"), row("open-bill", 100, "2026-06-10"), july ] ].each do |later_read|
        @account.entries.destroy_all
        @pluggy_account.update!(current_balance: 130, raw_transactions_payload: first_read)
        PluggyAccount::Processor.new(@pluggy_account.reload).process
        moved = @account.entries.find_by!(external_id: "old-installment")
        assert_equal Date.new(2026, 7, 20), moved.date

        @pluggy_account.update!(raw_transactions_payload: later_read)
        PluggyAccount::Processor.new(@pluggy_account.reload).process

        assert Entry.exists?(moved.id)
        assert_equal BigDecimal("95"), Account.find(@account.id).balance, "after a read of #{later_read.size} rows"
        assert_equal Money.new(130, "BRL"), Account.find(@account.id).projected_balance_money
      end
    end
  end

  private

    def balance_on(account, date)
      account.balances.find_by!(date: date).balance
    end

    def row(id, amount, date, billPostDate: nil, installmentNumber: nil, purchaseDate: nil, billId: nil)
      meta = { "billPostDate" => billPostDate, "installmentNumber" => installmentNumber, "purchaseDate" => purchaseDate, "billId" => billId }.compact
      {
        "id" => id, "amount" => amount, "date" => date, "currencyCode" => "BRL", "status" => "POSTED",
        "description" => id, "creditCardMetadata" => meta.presence
      }.compact
    end
end
