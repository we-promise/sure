class ZakatReview::HawlHistory
  attr_reader :sync_issues

  def initialize(date:, currency:, accounts:, shares:)
    @date, @currency, @accounts, @shares = date, currency, accounts, shares
    @ids = accounts.map(&:id)
    @sync_issues = []
  end

  def analyze(evidence:, gold_price:, other_value:)
    investment_ids = @accounts.select(&:investment?).map(&:id)
    ledger = Entry.where(account_id: @ids, entryable_type: %w[Transaction Valuation])
      .or(Entry.where(account_id: investment_ids, entryable_type: "Trade"))
      .where(excluded: false, date: ..(@date + 30)).excluding_scheduled.excluding_pending
      .excluding_split_parents.chronological.includes(:entryable)
    entries = ledger.group_by(&:account_id)
    balances = Balance.where(account_id: @ids, date: ..@date).order(:date, :currency)
      .pluck(:account_id, :currency, :date, :start_cash_balance, :end_cash_balance).group_by(&:first)
    linked = Account.linked.where(id: @ids).pluck(:id).to_set
    syncs = Sync.latest_by_syncable(@accounts)
    accounts = @accounts.to_h do |account|
      check_sync(account, syncs[[ "Account", account.id ]])
      history = entries.fetch(account.id, [])
      native = balances.fetch(account.id, []).select { |_, currency| currency == account.currency }
      snapshots = native.to_h { |_, _, date, _, value| [ date, value ] }
      opening = history.find do |entry|
        entry.date <= @date && entry.currency == account.currency && entry.entryable_type == "Valuation" && entry.entryable.opening_anchor?
      end
      opening_on = opening&.date
      opening_amount = account.investment? ? snapshots[opening_on] : opening&.amount
      opening_on = nil if opening_amount.nil?
      if linked.include?(account.id) && opening&.amount&.zero?
        # Linked accounts can start with a generated zero anchor. Coverage
        # starts with observed activity, even when sync generated older rows.
        observed = history.find do |entry|
          entry != opening && entry.date <= @date && (!account.investment? || !entry.valuation?)
        end&.date
        snapshots = observed ? snapshots.select { |day, _| day >= observed } : {}
        first = native.find { |_, _, date| date == observed }
        opening_on, opening_amount = first ? [ observed.prev_day, first[3] ] : [ nil, nil ]
      end
      [ account.id, ZakatReview::Hawl::Account.new(currency: account.currency, share: @shares.fetch(account.id),
        balances: snapshots, opening_on: opening_on, opening_amount: opening_amount, coverage_on: observed, linked: linked.include?(account.id)) ]
    end
    transactions = ledger.select { |entry| entry.entryable_type == "Transaction" }.index_by(&:entryable_id)
    pairs = Transfer.where(inflow_transaction_id: transactions.keys).or(Transfer.where(outflow_transaction_id: transactions.keys))
      .order(:id).pluck(:status, :inflow_transaction_id, :outflow_transaction_id)
    future_rates = pairs.filter_map do |status, incoming, outgoing|
      credit, debit = transactions.values_at(incoming, outgoing)
      if status == "confirmed" && credit && debit && credit.date <= @date && debit.date > @date && debit.currency != credit.currency
        [ debit.currency, credit.currency, debit.date ]
      end
    end.to_set
    # Brokerage valuations cover the full portfolio. Cash snapshots provide the dated cash observations.
    events = ledger.filter_map do |entry|
      next if entry.valuation? && investment_ids.include?(entry.account_id)

      event_for(entry)
    end
    ZakatReview::Hawl.new(date: @date, currency: @currency, accounts: accounts, events: events,
      pairs: pairs, rates: exchange_rates(accounts, future_rates), evidence: evidence, gold_price: gold_price, other_value: other_value)
  end

  private
    def check_sync(account, sync)
      if sync && (sync.full_resync_requested? || !sync.completed? || sync.error.present? || sync.children.any? { |child| child.error.present? })
        @sync_issues << account.name
      end
    end

    def exchange_rates(accounts, future_rates)
      currencies = @accounts.map(&:currency).uniq
      first = accounts.values.flat_map { |account| [ account.opening_on, account.balances.keys.min ] }.compact.min || @date
      last = future_rates.map(&:last).max || @date
      rates = ExchangeRate.where(from_currency: currencies + [ "XAU" ], to_currency: currencies + [ @currency ], date: first..last)
        .order(:from_currency, :to_currency, :date).pluck(:from_currency, :to_currency, :date, :rate)
      rates.filter_map do |from, to, date, rate|
        key = [ from, to, date ]
        [ key, rate ] if date <= @date || future_rates.include?(key)
      end.to_h
    end

    def event_for(entry)
      transaction = entry.entryable if entry.entryable_type == "Transaction"
      kind = if entry.trade?
        entry.amount.negative? ? :trade_proceeds : :cash
      elsif transaction.nil?
        :valuation
      elsif transaction.transfer?
        :transfer
      elsif entry.amount.negative? && refund?(entry, transaction)
        :refund
      else
        :cash
      end
      ZakatReview::Hawl::Event.new(id: entry.id, account_id: entry.account_id, transaction_id: transaction&.id,
        date: entry.date, amount: entry.amount, currency: entry.currency, kind: kind, name: entry.name)
    end

    def refund?(entry, transaction)
      transaction.extra&.dig("wise", "type") == "REFUND" ||
        entry.name.match?(/\b(?:refund(?:ed)?|chargeback|reversal)\b|استرداد/i) ||
        Transaction::LabelNormalizer.normalize(entry.name).rail == "refund"
    end
end
