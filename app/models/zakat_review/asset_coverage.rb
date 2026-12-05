class ZakatReview::AssetCoverage
  LIABILITIES = %w[CreditCard Loan OtherLiability].freeze
  PHYSICAL_ACCOUNT_TYPES = %w[OtherAsset Investment].freeze
  Valuation = Struct.new(:date, :end_balance)

  attr_reader :opening_dates, :accessible_ids, :commercial_receipts

  def initialize(review:, viewer:, selected:, balances:, rates:)
    @review, @date, @balances, @rates = review, review.assessment_date, balances, rates
    @inputs = review.answers.fetch("accounts", {})
    @accounts = selected.index_by(&:id)
    @accessible = viewer.accessible_accounts.historical.order(:id).to_a
    @accessible_ids = @accessible.map(&:id)
    @opening_entries = valuation_entries(selected, opening: true).group_by(&:account_id).transform_values(&:first)
    @opening_dates = @opening_entries.transform_values(&:date)
    @valuations = valuation_entries(selected, opening: false).index_by(&:account_id)
    @funding = evidenced_entries("funding_entry")
    @commercial_receipts = sale_receipts
  end

  def assess(account, input, metal_lots:)
    kind = input.fetch("kind")
    if kind == "metal"
      return linked_metal(account, metal_lots)
    end
    if metal_lots.lots.any? { |lot| lot.account_id == account.id }
      return review_row(account, :asset_double_count, kind: kind)
    end
    assessment(account, input, balance_for(account), acquired_on: @opening_dates[account.id])
  end

  def investment_holdings(account, input, metal_lots:)
    mode = input["holdings_treatment"]
    balance = @balances[[ account.id, account.currency ]]
    lots_linked = metal_lots.lots.any? { |lot| lot.account_id == account.id }
    return [] if [ nil, "", "trade" ].include?(mode) && !lots_linked && balance && balance.end_balance == balance.end_cash_balance

    if lots_linked || mode == "metal"
      if mode.present? && mode != "metal"
        return [ review_row(account, :asset_double_count, kind: "metal", suffix: "holdings") ]
      end
      row, issue = linked_metal(account, metal_lots)
      return [ [ row.merge(id: "#{account.id}:holdings"), issue ] ]
    end

    holdings = Holding.where(account: account, date: @date).where("qty > 0").order(:id)
      .pluck(:security_id, :currency, :qty, :amount)
    value = holdings.sum(&:last)
    return [ review_row(account, :asset_holdings, suffix: "holdings", classification: :outside_scope) ] if mode.blank?
    return [ review_row(account, :asset_investment, suffix: "holdings", classification: :religious_review) ] unless mode == "trade"
    unless balance && holdings.any? && holdings.all? { |_, currency, _, _| currency == account.currency } &&
        (balance.end_balance - balance.end_cash_balance - value).abs <= ZakatReview::Hawl::TOLERANCE
      return [ review_row(account, :asset_holdings, suffix: "holdings") ]
    end

    positions = Entry.where(account: account, entryable_type: "Trade", excluded: false, date: ..@date)
      .excluding_pending.excluding_split_parents
      .joins("INNER JOIN trades ON trades.id = entries.entryable_id").where(trades: { security_id: holdings.map(&:first) })
      .where("trades.qty > 0").order(:date, :id).pluck(:id, :date, "trades.security_id", "trades.qty")
    # A consolidated position is only automatic when the ledger identifies
    # its purchases and the confirmed commercial capital has one start date.
    if (holdings.map(&:first) - positions.map(&:third)).any? || (input["capital_origin"] == "new" && positions.map(&:second).uniq.size != 1)
      return [ review_row(account, :asset_capital, suffix: "holdings") ]
    end
    row, issue = assessment(account, input.merge("kind" => "trade"), balance, holding_value: value, acquired_on: positions.first&.second)
    [ [ row.merge(id: "#{account.id}:holdings", holdings: holdings, purchases: positions), issue ] ]
  end

  def scope_rows(rows)
    classified = rows.map { |row| row[:id] }.to_set
    @accessible.filter_map do |account|
      next if classified.include?(account.id) || @accounts.key?(account.id)

      if LIABILITIES.include?(account.accountable_type)
        { name: account.name, classification: :debt }
      elsif account.accountable_type == "Crypto"
        { name: account.name, classification: :religious_review }
      else
        { name: account.name, classification: :outside_scope }
      end
    end
  end

  private
    def valuation_entries(accounts, opening:)
      ids = accounts.reject { |account| account.depository? || account.investment? }.map(&:id)
      ids |= accounts.select(&:investment?).map(&:id) if opening
      dates = opening ? (..@date) : @date
      entries = Entry.where(account_id: ids, entryable_type: "Valuation", excluded: false, date: dates)
        .joins("INNER JOIN valuations ON valuations.id = entries.entryable_id")
      entries = entries.where(valuations: { kind: "opening_anchor" }) if opening
      entries.order(:date, :id).to_a
    end

    def balance_for(account)
      balance = @balances[[ account.id, account.currency ]]
      valuation = @valuations[account.id]
      balance || (Valuation.new(valuation.date, valuation.amount) if valuation&.currency == account.currency)
    end

    def evidenced_entries(key)
      references = @inputs.values.filter_map { |input| input[key].presence }
      references = references.select { |id| id.match?(ZakatReview::HawlEvidence::ENTRY_REFERENCE) }.map(&:downcase).tally
      ids = references.keys.select { |id| references[id] == 1 }
      Entry.where(id: ids, account_id: @accessible_ids, entryable_type: %w[Transaction Trade], excluded: false, date: ..@date)
        .excluding_pending.excluding_split_parents.index_by(&:id)
    end

    def sale_receipts
      receipts = evidenced_entries("sale_entry")
      @inputs.each_with_object({}) do |(id, facts), result|
        next unless facts["kind"] == "disposed" && facts["value_confirmed"] == "1" && facts["trade_intent"] == "1" &&
          facts["ownership_changed"] != "1" && facts["acquisition_method"] == "purchase"
        asset = @accounts[id]
        next unless asset && balance_for(asset)&.end_balance&.zero?
        opening = @opening_entries[id]
        receipt = receipts[facts["sale_entry"]&.downcase]
        next unless opening&.amount&.positive? && receipt&.transaction? && receipt.amount.negative? &&
          !receipt.entryable.transfer? && receipt.date >= opening.date && opening.currency == receipt.currency
        destination = @inputs[receipt.account_id]
        next unless destination && %w[cash rent].include?(destination["kind"]) && share(facts) &&
          share(facts) == share(destination)

        start = if facts["capital_origin"] == "new"
          opening.date
        elsif facts["capital_origin"] == "carried" && facts["capital_confirmed"] == "1" && facts["capital_evidence"].present?
          date = Date.iso8601(facts["capital_on"]) if facts["capital_on"].to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
          date if date && date <= opening.date
        end
        result[receipt.id] = [ opening.amount, start ] if start
      rescue Date::Error
        next
      end
    end

    def share(input)
      value = BigDecimal(input["share"].to_s, exception: false)
      value if value&.finite? && value.positive? && value <= 100
    end

    def traced_funding_start(funding, input, account)
      return unless funding && funding.amount.positive? && funding.currency == account.currency &&
        @opening_entries[account.id]&.amount == funding.amount
      wallet = @inputs[funding.account_id]
      return unless wallet && share(input) && share(input) == share(wallet)

      allocations = wallet["spending_sources"].to_s.lines.map { |line| line.strip.split(",", -1).map(&:strip) }
      matches = allocations.select { |debit, _, _| debit == funding.id }
      return unless matches.one?

      _, receipt, value = matches.first
      principal = @commercial_receipts[receipt]
      return unless principal && BigDecimal(value.to_s, exception: false) == funding.amount * share(wallet) / 100 &&
        allocations.count { |_, reference, _| reference == receipt } == 1 && funding.amount <= principal.first

      principal.last
    end

    def assessment(account, input, balance, holding_value: nil, acquired_on: nil)
      rate = account.currency == @review.currency ? 1 : @rates[account.currency]
      funding = @funding[input["funding_entry"]&.downcase]
      result = ZakatReview::AssetAssessment.new(account: account, input: input, date: @date, balance: balance, rate: rate,
        calendar_confirmed: @review.answers["calendar_confirmed"] == "1", funding: funding, funding_start: traced_funding_start(funding, input, account),
        holding_value: holding_value, acquired_on: acquired_on)
      [ result.row.to_h, result.issue ]
    end

    def linked_metal(account, metal_lots)
      if metal_lots.lots.any? { |lot| lot.account_id == account.id }
        [ { id: account.id, name: account.name, kind: "metal", classification: :metal }, nil ]
      else
        review_row(account, :asset_metal, kind: "metal")
      end
    end

    def review_row(account, issue, kind: "unknown", suffix: nil, classification: :insufficient)
      [ { id: [ account.id, suffix ].compact.join(":"), name: account.name, kind: kind, classification: classification }, issue ]
    end
end
