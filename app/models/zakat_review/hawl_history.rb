class ZakatReview::HawlHistory
  attr_reader :sync_issues

  def initialize(date:, currency:, accounts:, shares:)
    @date, @currency, @accounts, @shares = date, currency, accounts, shares
    @ids = accounts.map(&:id)
    @sync_issues = []
  end

  def analyze(evidence:, gold_price:, other_value:)
    ledger = Entry.where(account_id: @ids, entryable_type: %w[Transaction Valuation], excluded: false,
      date: ..(@date + 30)).excluding_scheduled.excluding_pending.excluding_split_parents.chronological.includes(:entryable)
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
      opening_on, opening_amount = opening&.date, opening&.amount
      if linked.include?(account.id) && opening_amount&.zero?
        # Linked accounts can start with a generated zero anchor. Coverage
        # starts with observed activity, even when sync generated older rows.
        observed = history.find { |entry| entry != opening && entry.date <= @date }&.date
        snapshots = observed ? snapshots.select { |day, _| day >= observed } : {}
        first = native.find { |_, _, date| date == observed }
        opening_on, opening_amount = first ? [ observed.prev_day, first[3] ] : [ nil, nil ]
      end
      [ account.id, ZakatReview::Hawl::Account.new(currency: account.currency, share: @shares.fetch(account.id),
        balances: snapshots, opening_on: opening_on, opening_amount: opening_amount, coverage_on: observed, linked: linked.include?(account.id)) ]
    end
    ids = ledger.select { |entry| entry.entryable_type == "Transaction" }.map(&:entryable_id)
    pairs = Transfer.where(inflow_transaction_id: ids).or(Transfer.where(outflow_transaction_id: ids))
      .order(:id).pluck(:status, :inflow_transaction_id, :outflow_transaction_id)
    ZakatReview::Hawl.new(date: @date, currency: @currency, accounts: accounts, events: ledger.map { |entry| event_for(entry) },
      pairs: pairs, rates: exchange_rates(accounts), evidence: evidence, gold_price: gold_price, other_value: other_value)
  end

  private
    def check_sync(account, sync)
      if sync && (sync.full_resync_requested? || !sync.completed? || sync.error.present? || sync.children.any? { |child| child.error.present? })
        @sync_issues << account.name
      end
    end

    def exchange_rates(accounts)
      currencies = @accounts.map(&:currency).uniq
      first = accounts.values.flat_map { |account| [ account.opening_on, account.balances.keys.min ] }.compact.min || @date
      ExchangeRate.where(from_currency: currencies + [ "XAU" ], to_currency: currencies + [ @currency ], date: first..@date)
        .order(:from_currency, :to_currency, :date).pluck(:from_currency, :to_currency, :date, :rate)
        .to_h { |from, to, date, rate| [ [ from, to, date ], rate ] }
    end

    def event_for(entry)
      transaction = entry.entryable if entry.entryable_type == "Transaction"
      kind = if transaction.nil?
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
