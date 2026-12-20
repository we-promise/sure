require "test_helper"

class PluggyAccount::CardPaymentTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    # Entries are dated relative to today; a fixed instant keeps one created
    # just before midnight from being a day older when it is classified.
    travel_to Time.zone.parse("2026-12-07 12:00")
    @card = accounts(:credit_card)
  end

  test "a fresh Pluggy card payment on the card waits for its debit" do
    assert_equal :awaiting_debit, PluggyAccount::CardPayment.status_for(card_payment(date: Date.current - 1))
    assert_equal :awaiting_debit, PluggyAccount::CardPayment.status_for(card_payment(date: Date.current - PluggyAccount::CardPayment::AWAITING_DEBIT_DAYS))
  end

  test "past the wait an uncategorized payment offers a manual match, a categorized one nothing" do
    entry = card_payment(date: Date.current - PluggyAccount::CardPayment::AWAITING_DEBIT_DAYS - 1)
    assert_equal :unmatched, PluggyAccount::CardPayment.status_for(entry)

    entry.transaction.update!(category: categories(:income))
    assert_nil PluggyAccount::CardPayment.status_for(entry.reload)
  end

  test "a payment categorized while it waits is no longer marked" do
    entry = card_payment(date: Date.current - 1)
    entry.transaction.update!(category: categories(:income))

    assert_nil PluggyAccount::CardPayment.status_for(entry.reload)
  end

  test "with automatic matching off a payment asks for a manual match from the start" do
    @card.family.update!(auto_match_transfers_disabled: true)

    assert_equal :manual_matching, PluggyAccount::CardPayment.status_for(card_payment(date: Date.current))
    assert_equal :manual_matching, PluggyAccount::CardPayment.status_for(card_payment(date: Date.current - PluggyAccount::CardPayment::AWAITING_DEBIT_DAYS - 1))

    entry = card_payment(date: Date.current)
    entry.transaction.update!(category: categories(:income))
    assert_nil PluggyAccount::CardPayment.status_for(entry.reload)
  end

  test "the mark goes away once the payment is matched with its debit" do
    entry = card_payment(date: Date.current - 1)
    debit = create_transaction(account: accounts(:depository), amount: 500, date: Date.current - 1)

    Transfer.create!(inflow_transaction: entry.transaction, outflow_transaction: debit.transaction, status: "pending")

    assert_nil PluggyAccount::CardPayment.status_for(entry.reload)
  end

  test "never marks the paying account's debit, another category, or a card charge" do
    debit = Entry.create!(account: accounts(:depository), name: "Pagamento de boleto", date: Date.current, currency: "USD", amount: 500,
                          entryable: Transaction.new(extra: { "pluggy" => { "category" => "Credit card payment" } }))
    assert_nil PluggyAccount::CardPayment.status_for(debit)

    assert_nil PluggyAccount::CardPayment.status_for(card_payment(category: "Transfer - PIX"))
    assert_nil PluggyAccount::CardPayment.status_for(card_payment(amount: 500))
    assert_nil PluggyAccount::CardPayment.status_for(create_transaction(account: @card, amount: -500))
  end

  # The code decides when Pluggy sent one; only an older row without it falls
  # back to the English label.
  test "a payment is recognised by Pluggy's category code before its label" do
    assert_equal :awaiting_debit, PluggyAccount::CardPayment.status_for(card_payment(category: "Pagamento de fatura", category_id: "05100000"))
    assert_nil PluggyAccount::CardPayment.status_for(card_payment(category_id: "05070000"))
    assert_equal :awaiting_debit, PluggyAccount::CardPayment.status_for(card_payment)
  end

  private
    def card_payment(date: Date.current, amount: -500, category: "Credit card payment", category_id: nil)
      pluggy = { "id" => SecureRandom.uuid, "category" => category, "category_id" => category_id }.compact
      Entry.create!(account: @card, name: "Pagamento recebido", date: date, currency: "USD", amount: amount,
                    entryable: Transaction.new(extra: { "pluggy" => pluggy }))
    end
end
