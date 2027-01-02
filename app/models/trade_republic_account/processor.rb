class TradeRepublicAccount::Processor
  attr_reader :trade_republic_account

  def initialize(trade_republic_account)
    @trade_republic_account = trade_republic_account
  end

  def process
    return unless account.present?

    exchange_securities = TradeRepublicAccount::SecurityPrefetcher.new(trade_republic_account).prefetch

    # Capture the reading's date before the import can cross midnight.
    date = Date.current

    # No reading yet is not a balance of zero: an account linked before its
    # first successful fetch keeps the balance it has.
    reading = trade_republic_account.current_balance.present?

    ActiveRecord::Base.transaction do
      total_balance = update_account_balance! if reading
      TradeRepublicAccount::HoldingsProcessor.new(trade_republic_account, exchange_securities: exchange_securities).process
      activities = TradeRepublicAccount::ActivitiesProcessor.new(
        trade_republic_account,
        exchange_securities: exchange_securities
      ).process

      if reading
        # TradeRepublicItem schedules account syncs after every account is processed.
        account.set_current_balance(
          total_balance,
          date: date,
          schedule_sync: false,
          reuse_explained_anchor: activities[:failed].zero?
        )
      end
    end

    account.broadcast_sync_complete
  end

  private

    def account
      @account ||= trade_republic_account.current_account
    end

    def update_account_balance!
      total_balance = trade_republic_account.account_balance || 0
      cash_balance = trade_republic_account.cash_balance || 0

      account.assign_attributes(
        balance: total_balance,
        cash_balance: trade_republic_account.holds_cash? ? cash_balance : 0,
        currency: trade_republic_account.currency
      )
      account.save!

      total_balance
    end
end
