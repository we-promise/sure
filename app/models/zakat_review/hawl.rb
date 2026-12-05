class ZakatReview::Hawl
  ZERO = BigDecimal("0")
  GRAMS_PER_TROY_OUNCE = BigDecimal("31.1034768")
  TOLERANCE = BigDecimal("0.00000001")

  Account = Struct.new(:currency, :share, :balances, :opening_on, :opening_amount, :coverage_on, :linked, keyword_init: true)
  Event = Struct.new(:id, :account_id, :transaction_id, :date, :amount, :currency, :kind, :name,
    :capital_amount, :capital_on, keyword_init: true)
  Lot = Struct.new(:reference, :name, :acquired_on, :original_amount, :original_currency,
                   :remaining, :provenance, :transferred, :in_transit, :start_on,
                   :matures_on, :progress, :status, :treatment, keyword_init: true)
  Transfer = Struct.new(:debit, :credit)
  Wallet = Struct.new(:start_on, :raw, :owned, :lots, :initialized, :last_activity, keyword_init: true)

  attr_reader :rows, :issues, :nisab_status, :fifo_used, :revision, :verified_since, :references

  def initialize(date:, currency:, accounts:, events:, pairs:, rates:, evidence:, gold_price:, other_value:, metal_lots: nil)
    @date, @currency, @accounts = date, currency, accounts
    @rates, @evidence, @gold_price, @other_value = rates, evidence, gold_price, other_value
    @metal_lots = metal_lots
    @issues, @rows, @transit, @early_credits, @references = [], {}, {}, {}, {}
    @events = events
    @wallets = accounts.transform_values do |account|
      opening = [ account.opening_on, account.balances.keys.min ].compact.min
      Wallet.new(start_on: opening, raw: ZERO, owned: ZERO, lots: [])
    end
    posted = events.filter_map { |event| event.transaction_id if event.date <= @date }.to_set
    relevant_pairs = pairs.select { |_, incoming, outgoing| posted.include?(incoming) || posted.include?(outgoing) }
    @pairs = index_transfers(relevant_pairs)
    read_corrections
    replay
    build_rows
    evidence_events = events.select { |event| event.date <= @date || @pairs.key?(event.id) }
    event_facts = evidence_events.map do |event|
      facts = event.to_h.except(:name)
      @metal_lots ? facts : facts.except(:capital_amount, :capital_on)
    end
    @revision = Digest::SHA256.hexdigest([ event_facts, relevant_pairs,
      accounts.transform_values(&:balances), rates, rows.transform_values { |row| row.except(:lots) }, nisab_status ].to_json)
  end

  def acquisition_maturity(date)
    ZakatReview::HawlCalendar.maturity(date: @date, acquired_on: date, verified_since: @verified_since,
      last_below: @last_below, calendar_confirmed: @evidence.calendar_confirmed)
  end

  private
    def read_corrections
      @acquisition_dates, @spending_sources, @income_treatments = {}, {}, {}
      by_account = @events.group_by(&:account_id)
      @opening_lots = @accounts.to_h do |id, account|
        wallet = @wallets.fetch(id)
        entries = by_account.fetch(id, []).select { |entry| entry.date <= @date && wallet.start_on && entry.date > wallet.start_on }
          .reject { |entry| entry.kind == :valuation || (@pairs.key?(entry.id) && @pairs[entry.id].nil?) }.index_by(&:id)
        @references[id] = entries.values.reverse.first(20)
        @issues |= [ :balance ] if wallet.start_on && by_account.fetch(id, []).any? { |entry| entry.date < wallet.start_on && entry.kind != :valuation }
        @acquisition_dates.merge!(@evidence.acquisition_dates(id, entries))
        @spending_sources.merge!(@evidence.spending_sources(id, entries))
        @income_treatments.merge!(@evidence.income_treatments(id, entries)) if @metal_lots
        [ id, @evidence.opening(id, wallet.start_on || @date, opening_amount(account, wallet)) ]
      end
    end

    def index_transfers(pairs)
      by_transaction = @events.select(&:transaction_id).index_by(&:transaction_id)
      pairs.each_with_object({}) do |(status, incoming_id, outgoing_id), result|
        credit, debit = by_transaction.values_at(incoming_id, outgoing_id)
        proven = status == "confirmed" && credit && debit && transfer_supported?(debit, credit)
        pair = proven ? Transfer.new(debit, credit) : nil
        result[credit.id] = pair if credit
        result[debit.id] = pair if debit
      end
    end

    def transfer_supported?(debit, credit)
      source, destination = @accounts.values_at(debit.account_id, credit.account_id)
      return false if source.share != destination.share || debit.currency != source.currency || credit.currency != destination.currency
      return false unless debit.amount.positive? && credit.amount.negative?
      return false unless [ debit, credit ].all? { |entry| @wallets.fetch(entry.account_id).start_on&.<(entry.date) }

      ZakatReview::Transfers.reconciled_amounts?(debit, credit, rate(debit.currency, credit.currency, debit.date))
    end

    def replay
      days = @events.select { |entry| entry.date <= @date }.group_by(&:date)
      first = [ @wallets.values.filter_map(&:start_on).min, @metal_lots&.first_gold_date ].compact.min || @date
      first.upto(@date) do |day|
        @accounts.each do |id, account|
          wallet = @wallets.fetch(id)
          open_wallet(id, account, wallet) if wallet.start_on == day
        end
        # Deposits settle before spends on the same posting day. Ledger ordering
        # within each group is stable, including when imported dates tie.
        transactions, valuations = days.fetch(day, []).partition { |entry| entry.kind != :valuation }
        transactions.partition { |entry| entry.amount.negative? && !@pairs.key?(entry.id) }.each do |group|
          group.each { |entry| apply_entry(entry) }
        end
        valuations.each { |entry| apply_entry(entry) }
        @accounts.each do |id, account|
          wallet = @wallets.fetch(id)
          observed = account.balances[day]
          reconcile(wallet, account, observed) if observed && wallet.initialized
          settled = wallet.raw - @early_credits.fetch(id, ZERO)
          @issues |= [ :reconciliation ] if (wallet.owned - [ settled, 0 ].max * account.share).abs > TOLERANCE
        end
        track_nisab(day)
      end
    end

    def opening_amount(account, wallet)
      (wallet.start_on == account.opening_on ? account.opening_amount : account.balances[wallet.start_on]) || ZERO
    end

    def open_wallet(id, account, wallet)
      wallet.initialized = true
      wallet.raw = opening_amount(account, wallet)
      dated = @opening_lots.fetch(id)
      dated.each_with_index do |(acquired_on, amount), index|
        add_lot(wallet, amount * account.share, account.currency, reference: "opening-#{id}-#{index + 1}", acquired_on: acquired_on, provenance: :confirmed)
      end
      remainder = wallet.raw - dated.sum(&:last)
      add_lot(wallet, remainder * account.share, account.currency, provenance: :unknown)
    end

    def apply_entry(entry)
      wallet = @wallets.fetch(entry.account_id)
      return unless wallet.initialized && entry.date > wallet.start_on
      account = @accounts.fetch(entry.account_id)
      if entry.currency != account.currency
        @issues |= [ :ledger_currency ]
        return
      end
      wallet.last_activity = entry.date
      if entry.kind == :valuation
        reconcile(wallet, account, entry.amount)
        return
      end
      previous = wallet.raw
      wallet.raw -= entry.amount
      if (pair = @pairs[entry.id])
        apply_transfer(pair, entry, account, wallet)
      elsif entry.kind == :transfer || @pairs.key?(entry.id)
        @issues |= [ :transfer ]
        apply_cash(entry, account, wallet, previous, unknown: true)
      else
        apply_cash(entry, account, wallet, previous, unknown: %i[refund trade_proceeds].include?(entry.kind))
      end
    end

    def apply_cash(entry, account, wallet, previous, unknown:)
      if entry.amount.positive?
        outflow = ([ previous, 0 ].max - [ wallet.raw, 0 ].max) * account.share
        consume(wallet, outflow, entry.id)
      elsif entry.amount.negative?
        available = [ wallet.raw, 0 ].max - [ previous, 0 ].max
        override = @acquisition_dates[entry.id]
        income = @income_treatments[entry.id]
        if entry.capital_on && !override && !income && available == -entry.amount
          principal = [ entry.capital_amount, available ].min
          add_lot(wallet, principal * account.share, account.currency, reference: entry.id, name: entry.name,
            acquired_on: entry.capital_on, provenance: :confirmed)
          add_lot(wallet, (available - principal) * account.share, account.currency, reference: entry.id, name: entry.name,
            acquired_on: entry.date, provenance: :ledger)
          return
        end
        treatment = if income == "excluded"
          :excluded
        elsif (entry.kind == :income_review && income.nil?) || (income == "returned_principal" && !override)
          :review
        end
        date = override || (entry.date if %w[independent separated_profit].include?(income) || !unknown)
        provenance = override ? :confirmed : (date ? :ledger : :unknown)
        add_lot(wallet, available * account.share, account.currency, reference: entry.id, name: entry.name,
          acquired_on: date, provenance: provenance, treatment: treatment)
      end
    end

    def apply_transfer(pair, entry, account, wallet)
      debit, credit = pair.debit, pair.credit
      if entry == debit
        amount = debit.amount * account.share
        pieces = consume(wallet, amount, entry.id)
        if amount - pieces.sum(&:remaining) > TOLERANCE
          @issues |= [ :transfer ]
          pieces << Lot.new(original_amount: amount, original_currency: account.currency,
            remaining: amount - pieces.sum(&:remaining), provenance: :unknown)
        end
        if credit.date > debit.date
          @transit[credit.id] = [ debit.account_id, pieces ]
        else
          @early_credits[credit.account_id] += credit.amount if credit.date < debit.date
          receive_transfer(pair, pieces)
        end
      elsif credit.date > debit.date
        transit = @transit.delete(credit.id)
        return @issues |= [ :transfer ] unless transit
        receive_transfer(pair, transit.last)
      elsif credit.date < debit.date
        @early_credits[credit.account_id] = @early_credits.fetch(credit.account_id, ZERO) - credit.amount
      end
    end

    def receive_transfer(pair, pieces)
      account = @accounts.fetch(pair.credit.account_id)
      wallet = @wallets.fetch(pair.credit.account_id)
      total = -pair.credit.amount * account.share
      debit = pair.debit.amount * @accounts.fetch(pair.debit.account_id).share
      pieces.each_with_index do |lot, index|
        converted = index == pieces.size - 1 ? total : (lot.remaining * (-pair.credit.amount * account.share) / debit).round(12)
        wallet.lots << lot.dup.tap do |piece|
          piece.remaining = converted
          piece.transferred = true
        end
        wallet.owned += converted
        total -= converted
      end
    end

    def consume(wallet, amount, entry_id = nil)
      pieces = []
      requested = @spending_sources[entry_id] || []
      requested.each do |reference, portion|
        candidates = wallet.lots.select { |lot| lot.reference == reference }
        raise ZakatReview::HawlEvidence::Invalid if portion > amount || portion > candidates.sum(&:remaining)
        take_lots(candidates, portion, pieces)
        amount -= portion
      end
      available = wallet.lots.select { |lot| lot.remaining.positive? }.sort_by { |lot| [ lot.acquired_on || @date.next_day, lot.reference.to_s ] }
      if amount.positive? && amount < available.sum(&:remaining) && available.map { |lot| [ lot.acquired_on, lot.treatment ] }.uniq.size > 1
        @fifo_used = true
      end
      take_lots(available, amount, pieces)
      wallet.lots.reject! { |lot| lot.remaining.zero? }
      wallet.owned -= pieces.sum(&:remaining)
      pieces
    end

    def take_lots(lots, amount, pieces)
      lots.each do |lot|
        break unless amount.positive?
        taken = [ amount, lot.remaining ].min
        next unless taken.positive?
        pieces << lot.dup.tap { |piece| piece.remaining = taken }
        lot.remaining -= taken
        amount -= taken
      end
    end

    def add_lot(wallet, amount, currency, **attributes)
      return unless amount.positive?
      wallet.lots << Lot.new(original_amount: amount, original_currency: currency, remaining: amount, **attributes)
      wallet.owned += amount
    end

    def reconcile(wallet, account, observed)
      return if (wallet.raw - observed).abs <= TOLERANCE
      @issues |= [ :reconciliation ]
      difference = ([ observed, 0 ].max - [ wallet.raw, 0 ].max) * account.share
      wallet.raw = observed
      if difference.positive?
        add_lot(wallet, difference, account.currency, provenance: :unknown)
      elsif difference.negative?
        consume(wallet, -difference)
      end
    end

    def rate(from, to, date)
      return 1 if from == to
      value = @rates[[ from, to, date ]]
      value if value&.positive?
    end

    def track_nisab(day)
      @nisab_status = nisab_on(day)
      if @nisab_status == :above
        @verified_since ||= day
      else
        @verified_since = nil
        @last_below = day if @nisab_status == :below
      end
    end

    def nisab_on(day)
      historical_gold = day == @date ? ZERO : (@metal_lots&.gold_on(day) || ZERO)
      threshold_grams = [ ZakatReview::Calculation::GOLD_NISAB - historical_gold, 0 ].max
      return :above if threshold_grams.zero?

      pool = cash_pool(day)
      return :unverified unless pool
      other_assets = day == @date ? @other_value : @evidence.historical_assets[day]
      pool += other_assets || ZERO
      tracked_gold = (@metal_lots&.gold_on(@date) || ZERO) * @gold_price
      quote = if day == @date
        @gold_price
      else
        @evidence.historical_prices[day] || rate("XAU", @currency, day)&./(GRAMS_PER_TROY_OUNCE)
      end
      if quote
        return :above if pool >= quote * threshold_grams
        return :below if day == @date || (@evidence.scope_complete && (other_assets || @other_value == tracked_gold))
      elsif (ceiling = @evidence.ceiling_on(day))
        return :above if pool >= ceiling * threshold_grams
      end
      :unverified
    end

    def cash_pool(day)
      balances = owned_balances
      @accounts.sum do |id, account|
        wallet = @wallets.fetch(id)
        return if account.coverage_on && day < account.coverage_on
        return unless wallet.initialized || (!account.linked && account.opening_on && account.opening_amount&.zero?)
        amount = balances.fetch(id)
        next ZERO if amount.zero?
        fx = rate(account.currency, @currency, day)
        return unless fx
        amount * fx
      end
    end

    def owned_balances
      amounts = @wallets.transform_values { |wallet| wallet.owned - wallet.lots.select(&:treatment).sum(&:remaining) }
      @transit.each_value { |id, pieces| amounts[id] += pieces.reject(&:treatment).sum(&:remaining) }
      amounts
    end

    def build_rows
      transit = @transit.values.group_by(&:first)
      @rows = @accounts.to_h do |id, account|
        wallet = @wallets.fetch(id)
        balance_date = account.balances.keys.max
        closing = wallet.initialized && balance_date && (balance_date == @date ||
          (!account.linked && balance_date >= (wallet.last_activity || wallet.start_on)))
        @issues |= [ :balance ] unless closing
        lots = wallet.lots + transit.fetch(id, []).flat_map do |_, pieces|
          pieces.map { |lot| lot.dup.tap { |piece| piece.in_transit = true } }
        end
        lots.each { |lot| classify(lot) }
        total = lots.reject(&:treatment).sum(&:remaining)
        mature, pending, unknown = %i[mature pending unknown].map do |status|
          lots.select { |lot| lot.status == status }.sum(&:remaining)
        end
        fx = rate(account.currency, @currency, @date)
        @issues |= [ :exchange ] if total.positive? && !fx
        adjustment = (lots.sum(&:remaining) - wallet.owned) / account.share - @early_credits.fetch(id, ZERO)
        result = { balance: closing ? wallet.raw : nil, balance_date: balance_date, opening_on: wallet.start_on,
                opening_balance: opening_amount(account, wallet), transfer: adjustment, owned: total, mature: mature,
                pending: pending, unknown: unknown, lots: lots, rate: fx }
        if @metal_lots
          result[:excluded] = lots.select { |lot| lot.treatment == :excluded }.sum(&:remaining)
          result[:unclassified] = lots.select { |lot| lot.treatment == :review }.sum(&:remaining)
          @issues |= [ :income ] if result[:unclassified].positive?
        end
        [ id, result ]
      end
      @issues |= [ :fifo ] if fifo_used && !@evidence.fifo_confirmed && @nisab_status != :below
      @issues |= [ :hawl_unknown ] if @rows.values.any? { |row| row[:unknown].positive? } && @nisab_status != :below
    end

    def classify(lot)
      if @metal_lots
        result = lot.treatment ? { status: lot.treatment } : acquisition_maturity(lot.acquired_on)
        lot.status, lot.start_on, lot.matures_on = result.values_at(:status, :start_on, :matures_on)
        if lot.start_on
          lot.progress = [ (((@date - lot.start_on) * 100) / (lot.matures_on - lot.start_on)).floor, 100 ].min
        end
        return
      end
      lot.status = :unknown
      return unless lot.acquired_on
      earliest = [ lot.acquired_on, @last_below&.next_day ].compact.max
      tolerance = @evidence.calendar_confirmed ? 0 : 1
      if @verified_since
        lot.start_on = [ earliest, @verified_since ].max
        lot.matures_on = ZakatReview::HawlCalendar.anniversary(lot.start_on)
        lot.progress = [ (((@date - lot.start_on) * 100) / (lot.matures_on - lot.start_on)).floor, 100 ].min
        return lot.status = :mature if @date >= lot.matures_on + tolerance
      end
      lot.status = :pending if @date < ZakatReview::HawlCalendar.anniversary(earliest) - tolerance
    end
end
