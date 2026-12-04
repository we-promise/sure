# frozen_string_literal: true

class CoverflexAccount::Processor
  attr_reader :coverflex_account

  def initialize(coverflex_account)
    @coverflex_account = coverflex_account
  end

  def process
    account = coverflex_account.current_account
    return unless account

    account.update!(
      balance: coverflex_account.current_balance,
      cash_balance: coverflex_account.current_balance,
      currency: coverflex_account.currency
    )

    Array(coverflex_account.raw_transactions_payload).each do |movement|
      CoverflexEntry::Processor.new(movement, coverflex_account: coverflex_account).process
    end
  end
end
