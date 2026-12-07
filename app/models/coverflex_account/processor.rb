# frozen_string_literal: true

class CoverflexAccount::Processor
  class ProcessingError < StandardError; end

  attr_reader :coverflex_account

  def initialize(coverflex_account)
    @coverflex_account = coverflex_account
  end

  def process
    account = coverflex_account.current_account
    return unless account

    date = Date.current
    Account.transaction do
      account.update!(
        cash_balance: coverflex_account.current_balance,
        currency: coverflex_account.currency
      )

      Array(coverflex_account.raw_transactions_payload).each do |movement|
        CoverflexEntry::Processor.new(movement, coverflex_account: coverflex_account).process
      end

      result = account.set_current_balance(
        coverflex_account.current_balance, date: date, schedule_sync: false, reuse_explained_anchor: false
      )
      raise ProcessingError, "Failed to set current balance: #{result.error}" unless result.success?

      unless result.historical?
        anchor = account.valuations.current_anchor.includes(:entry)
          .max_by { |valuation| [ valuation.entry.date, valuation.entry.created_at, valuation.entry.id ] }
        anchor.entry.update!(currency: account.currency) if anchor && anchor.entry.currency != account.currency
      end
    end
  end
end
