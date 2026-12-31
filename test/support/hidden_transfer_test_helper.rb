module HiddenTransferTestHelper
  # A transfer from +from+ (Checking, which family_member can open) into a new
  # account only family_admin can open, with the names Sure gives its legs and
  # fee: "Transfer to Hidden Savings", "Transfer fee — Transfer to Hidden Savings".
  def create_transfer_to_hidden_account(name: "Hidden Savings", accountable: Depository.new, from: accounts(:depository),
                                        date: Date.current, amount: 100, source_fee_amount: nil)
    family = from.family
    hidden = family.accounts.create!(name: name, owner: users(:family_admin), balance: 0, currency: "USD", accountable: accountable)

    Transfer::Creator.new(
      family: family, source_account_id: from.id, destination_account_id: hidden.id,
      date: date, amount: amount, source_fee_amount: source_fee_amount
    ).create
  end

  # The outflow leg of such a transfer, released from it and then matched
  # (+status+) to a deposit into "Open Savings", which family_member can open
  # and write to: both sides of the new transfer are theirs, yet the leg's name
  # still reads "Transfer to Hidden Savings". Returns the new transfer.
  def match_leg_released_from_hidden_account(status: "confirmed")
    released = create_transfer_to_hidden_account
    released.reload.destroy!
    open_account = accounts(:depository).family.accounts.create!(name: "Open Savings", owner: users(:family_admin), balance: 0,
                                                                 currency: "USD", accountable: Depository.new)
    open_account.account_shares.create!(user: users(:family_member), permission: "full_control")
    deposit = open_account.entries.create!(name: "Deposit", date: Date.current, amount: -100, currency: "USD", entryable: Transaction.new)

    Transfer.create!(inflow_transaction: deposit.transaction, outflow_transaction: Transaction.find(released.outflow_transaction_id), status: status).tap do |transfer|
      transfer.outflow_transaction.update!(kind: "funds_movement") if transfer.confirmed?
    end
  end

  # The entry of such a transfer's 2 USD fee: "Transfer fee — Transfer to Hidden Savings".
  def create_transfer_fee_to_hidden_account
    create_transfer_to_hidden_account(source_fee_amount: 2).fee_transactions.sole.entry
  end

  # A bill made from such a fee with "Mark as recurring", on Checking:
  # "Transfer fee — Transfer to Hidden Savings".
  def create_series_from_transfer_fee_to_hidden_account
    RecurringTransaction.create_from_transaction(create_transfer_fee_to_hidden_account.transaction)
  end
end
