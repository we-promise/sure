# frozen_string_literal: true

class OpenBankingIoAccount::Processor
  def initialize(open_banking_io_account)
    @open_banking_io_account = open_banking_io_account
  end

  # Returns whether every transaction was imported. The fetched transactions are
  # dropped afterwards: left in place, they would be imported as the history of
  # the next account this one is linked to.
  def process
    return true if open_banking_io_account.raw_transactions_payload.nil?

    account = open_banking_io_account.current_account
    account.update!(currency: open_banking_io_account.currency) if open_banking_io_account.raw_payload["currency"].present?
    imported_all = OpenBankingIoAccount::Transactions::Processor.new(open_banking_io_account).process
    update_balance(account, imported_all: imported_all)
    open_banking_io_account.update!(raw_transactions_payload: nil)

    imported_all
  end

  private

    attr_reader :open_banking_io_account

    def update_balance(account, imported_all:)
      balance = open_banking_io_account.reported_balance_for(account.accountable_type)
      return if balance.nil?

      result = account.set_current_balance(balance, date: open_banking_io_account.balance_date, schedule_sync: false, reuse_explained_anchor: imported_all)
      raise "Failed to set current balance: #{result.error}" unless result.success?
    end
end
