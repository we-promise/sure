require "test_helper"

class BunqItem::SelfTransferLinkerTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)
    @item = BunqItem.create!(family: @family, name: "bunq", api_key: "sandbox_bunq_api_key")
    @main_bunq = bunq_account(id: "1", iban: "NL00BUNQ0000000001", name: "bunq Main")
    @savings_bunq = bunq_account(id: "2", iban: "NL00BUNQ0000000002", name: "bunq Savings")
    @main = link(@main_bunq, "bunq Main")
    @savings = link(@savings_bunq, "bunq Savings")
  end

  test "links the two legs of a move between the connection's own accounts" do
    outgoing = leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    incoming = leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)

    assert_equal 1, BunqItem::SelfTransferLinker.new(@item).link!

    transfer = outgoing.reload.transaction.transfer
    assert_not_nil transfer
    assert transfer.confirmed?
    assert_equal incoming.transaction, transfer.inflow_transaction
    assert_equal outgoing.transaction, transfer.outflow_transaction
    assert_equal "funds_movement", incoming.reload.transaction.kind
  end

  # Sure's own matcher proposes the pair as a pending transfer as soon as both legs
  # exist, before this linker runs. bunq proves the pairing with the counterparty
  # IBAN, so the proposal is this linker's to confirm — skipping a leg that already
  # carries a transfer left the family confirming every savings move by hand.
  test "confirms the pending pair the family's matcher proposed" do
    outgoing = leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    incoming = leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)
    pending = Transfer.create!(
      inflow_transaction: incoming.transaction,
      outflow_transaction: outgoing.transaction,
      status: "pending"
    )

    assert_equal 1, BunqItem::SelfTransferLinker.new(@item).link!

    assert pending.reload.confirmed?, "expected the proposed pair to be confirmed"
    assert_equal "funds_movement", incoming.reload.transaction.kind
  end

  test "leaves a pair on different days unlinked" do
    leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number, date: Date.new(2026, 12, 1))
    leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number, date: Date.new(2026, 12, 2))

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_empty family_transfers
    assert_equal "standard", @main.entries.sole.reload.transaction.kind
  end

  test "leaves a pair whose amounts do not mirror unlinked" do
    leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    leg(account: @savings, amount: -24.50, counterparty_iban: @main_bunq.account_number)

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_empty family_transfers
  end

  test "never links against an account of a different bunq connection" do
    other_item = BunqItem.create!(family: families(:dylan_family), name: "other bunq", api_key: "another_key")
    other_bunq = BunqAccount.create!(
      bunq_item: other_item, bunq_account_id: "9", name: "other", currency: "EUR",
      current_balance: 0, account_number: "NL00BUNQ0000000009"
    )
    other_account = Account.create!(
      family: families(:dylan_family), name: "other", accountable: Depository.new(subtype: "checking"),
      balance: 0, currency: "EUR"
    )
    AccountProvider.create!(account: other_account, provider: other_bunq)

    leg(account: @main, amount: 25, counterparty_iban: other_bunq.account_number)
    leg(account: other_account, amount: -25, counterparty_iban: @main_bunq.account_number)

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_empty family_transfers
  end

  test "leaves a pair in different currencies unlinked" do
    leg(account: @main, amount: 25, currency: "EUR", counterparty_iban: @savings_bunq.account_number)
    leg(account: @savings, amount: -25, currency: "USD", counterparty_iban: @main_bunq.account_number)

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_empty family_transfers
  end

  test "leaves a pair unlinked when the counterpart leg points somewhere else" do
    leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    leg(account: @savings, amount: -25, counterparty_iban: "NL00BUNQ0000000099")

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_empty family_transfers
  end

  test "links a pair once the second leg arrives on a later sync" do
    outgoing = leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_nil outgoing.reload.transaction.transfer

    leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)

    assert_equal 1, BunqItem::SelfTransferLinker.new(@item).link!
    assert_not_nil outgoing.reload.transaction.transfer
  end

  test "does not recreate a pair a person removed" do
    outgoing = leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    incoming = leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)
    Transfer::Matcher.new(outgoing.transaction).match_with!(incoming.transaction).reject!

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_empty family_transfers
    assert_equal 1, RejectedTransfer.where(inflow_transaction_id: @family.transactions.select(:id)).count
  end

  test "records the linked count in the sync stats" do
    leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)
    stats = {}

    BunqItem::SelfTransferLinker.new(@item, stats: stats).link!

    assert_equal 1, stats["transfers_linked"]
  end

  test "recognises its own link so removing it can reject the pair" do
    outgoing = leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    incoming = leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)
    transfer = Transfer::Matcher.new(outgoing.transaction).match_with!(incoming.transaction)

    assert BunqItem::SelfTransferLinker.relinks?(transfer)
  end

  # A note or a fee on the transfer does not stop the next sync from pairing the
  # same two legs again, so removing such a transfer has to reject the pair.
  test "still recognises its own link after a person annotated it" do
    outgoing = leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    incoming = leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)
    transfer = Transfer::Matcher.new(outgoing.transaction).match_with!(incoming.transaction)
    transfer.update!(notes: "our own move")

    assert BunqItem::SelfTransferLinker.relinks?(transfer),
      "an annotated link must be rejected, not deleted and recreated"
  end

  # Without an IBAN an account cannot identify a counterparty; keying both under
  # nil would pair two unrelated payments that mirror each other on the same day.
  test "never pairs two accounts that carry no IBAN" do
    @main_bunq.update!(account_number: nil)
    @savings_bunq.update!(account_number: nil)
    leg(account: @main, amount: 25, counterparty_iban: nil)
    leg(account: @savings, amount: -25, counterparty_iban: nil)

    assert_equal 0, BunqItem::SelfTransferLinker.new(@item).link!
    assert_empty family_transfers
  end

  # A note on the transfer does not stop the next sync from pairing the same legs,
  # so the pair must be rejected on removal rather than deleted and recreated.
  test "recognises a link it made even when a person annotated it" do
    outgoing = leg(account: @main, amount: 25, counterparty_iban: @savings_bunq.account_number)
    incoming = leg(account: @savings, amount: -25, counterparty_iban: @main_bunq.account_number)
    transfer = Transfer::Matcher.new(outgoing.transaction).match_with!(incoming.transaction)
    transfer.update!(notes: "moved for rent")

    assert BunqItem::SelfTransferLinker.relinks?(transfer)
  end

  test "does not claim a transfer whose legs are not bunq payments" do
    outgoing = create_transaction(account: @main, amount: 25, date: Date.new(2026, 12, 1), currency: "EUR")
    incoming = create_transaction(account: @savings, amount: -25, date: Date.new(2026, 12, 1), currency: "EUR")
    transfer = Transfer::Matcher.new(outgoing.transaction).match_with!(incoming.transaction)

    refute BunqItem::SelfTransferLinker.relinks?(transfer)
  end

  private

    # Fixture families carry their own transfers, so assertions stay inside this one.
    def family_transfers
      Transfer.where(inflow_transaction_id: @family.transactions.select(:id))
    end

    def bunq_account(id:, iban:, name:)
      BunqAccount.create!(
        bunq_item: @item,
        bunq_account_id: id,
        name: name,
        currency: "EUR",
        current_balance: 0,
        account_number: iban
      )
    end

    def link(bunq_account, name)
      account = Account.create!(
        family: @family,
        name: name,
        accountable: Depository.new(subtype: "checking"),
        balance: 0,
        currency: "EUR"
      )
      AccountProvider.create!(account: account, provider: bunq_account)
      account
    end

    # One bunq payment: the entry the processor would have written, carrying the
    # counterparty IBAN in the provider metadata the linker reads.
    def leg(account:, amount:, counterparty_iban:, date: Date.new(2026, 12, 1), currency: "EUR",
            name: "B.O. Lorenzen", external_id: SecureRandom.hex(4))
      create_transaction(
        account: account,
        amount: amount,
        date: date,
        currency: currency,
        name: name,
        source: "bunq",
        external_id: external_id,
        entryable: Transaction.new(extra: { "bunq" => { "counterparty_iban" => counterparty_iban } })
      )
    end
end
