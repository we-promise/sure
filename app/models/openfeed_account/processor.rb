# frozen_string_literal: true

class OpenfeedAccount::Processor
  attr_reader :openfeed_account, :as_of

  def initialize(openfeed_account, as_of: openfeed_account.openfeed_item.local_date)
    @openfeed_account = openfeed_account
    @as_of = as_of
  end

  def process
    account = openfeed_account.current_account

    # Until a balance is read, openfeed_account.currency is only a fallback
    account.update!(currency: openfeed_account.currency) if openfeed_account.current_balance

    transactions = OpenfeedAccount::Transactions::Processor.new(openfeed_account).process

    # After the import, because the anchor is judged against the imported entries
    balance_recorded = update_account_balance(account, reuse_explained_anchor: transactions[:success])

    OpenfeedAccount::LoanDetailsProcessor.new(openfeed_account, as_of: as_of).process

    account.broadcast_sync_complete

    { success: transactions[:success] && balance_recorded }
  end

  private

    # Returns false only when there is a balance and it could not be recorded
    def update_account_balance(account, reuse_explained_anchor:)
      return true if openfeed_account.current_balance.nil? || balance_date.nil?

      balance = openfeed_account.balance_for(account.accountable_type)
      # The syncer schedules the account syncs once every account is processed
      result = account.set_current_balance(balance, date: balance_date, schedule_sync: false,
                                           reuse_explained_anchor: reuse_explained_anchor)
      unless result.success?
        capture_anchor_failure(result)
        return false
      end

      # A balance older than the anchor describes a past day, not today's
      account.update!(cash_balance: balance) unless result.historical?
      true
    end

    # A balance kept after a failed fetch still describes the day it was read
    def balance_date
      fetched_at = openfeed_account.balance_fetched_at
      openfeed_account.openfeed_item.local_date(fetched_at) if fetched_at
    end

    # set_current_balance reports a failed write only through its result
    def capture_anchor_failure(result)
      openfeed_account.openfeed_item.capture_debug_log("Failed to set the current balance: #{result.error}",
                                                       level: "error", source: self.class.name,
                                                       openfeed_account: openfeed_account, balance_date: balance_date.to_s)
    end
end
