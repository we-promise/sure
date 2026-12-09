# frozen_string_literal: true

class WebullAccount::Processor
  include WebullAccount::DataHelpers

  attr_reader :webull_account

  def initialize(webull_account)
    @webull_account = webull_account
  end

  def process
    account = webull_account.current_account
    return unless account

    balance = total_balance
    account.update!(balance: balance, cash_balance: webull_account.cash_balance || 0, currency: webull_account.currency || account.currency)

    holdings = webull_account.raw_holdings_payload.present?
    activities = webull_account.raw_activities_payload.present?
    WebullAccount::HoldingsProcessor.new(webull_account).process if holdings
    WebullAccount::ActivitiesProcessor.new(webull_account).process if activities

    # Anchor only after importing: Account::CurrentBalanceManager judges it against the imported ledger.
    account.set_current_balance(balance)
    account.broadcast_sync_complete

    { holdings_processed: holdings, activities_processed: activities }
  end

  private

    # Webull's net liquidation value already includes cash; summing positions is the fallback.
    def total_balance
      return webull_account.current_balance if webull_account.current_balance.present?

      holdings_value = Array(webull_account.raw_holdings_payload).sum { |holding| WebullAccount::HoldingsProcessor.market_value(holding) || 0 }
      holdings_value + (webull_account.cash_balance || 0)
    end
end
