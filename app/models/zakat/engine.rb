class Zakat::Engine
  Contract = Zakat::Contract
  ZERO = Contract::ZERO
  ONE = Contract::ONE

  def call(input)
    policy = input.policy
    policy = nil unless policy&.supported? && [ policy.id, policy.version ] == [ input.policy_id, input.rule_version ]
    ending = summarize(input.items, input.liabilities, input.assessment_date, input.currency, policy)
    start = input.history.start_snapshot
    starting = summarize(start.items, start.liabilities, start.date, input.currency, policy) if start
    start_nisab = threshold(input, policy, start.date) if policy && start
    end_nisab = threshold(input, policy, input.assessment_date) if policy
    reasons = review_reasons(input, policy, start, starting, ending, start_nisab, end_nisab)
    complete = reasons.empty?
    status, estimate, decision = eligibility(input, starting, ending, start_nisab, end_nisab, policy) if complete
    reasons << decision if decision
    completeness = if complete
      :complete
    elsif ending.subtotal
      :partial
    else
      :blocked
    end
    status ||= :needs_review
    group = Contract::MonetaryGroup.new(group_id: "monetary_cash", policy_id: policy&.id, rule_version: policy&.version,
      currency: input.currency, start_date: start&.date, end_date: input.assessment_date, gross_eligible: (ending.gross if complete),
      eligible_deductions: (ending.deductions if complete), net_zakatable: (ending.net if complete), start_nisab:,
      end_nisab:, rate: policy&.rate, estimated_amount: estimate, completeness:, eligibility_status: status, reason_codes: reasons.freeze)
    result = Contract::AssessmentResult.new(contract_version: input.contract_version, policy_id: policy&.id, rule_version: policy&.version,
      requested_date: input.requested_date, assessment_date: input.assessment_date, currency: input.currency,
      observed_at: input.observed_at, input_revision: input.input_revision, completeness:, eligibility_status: status,
      result_kind: :live_estimate, payment_status: :not_tracked, supported_subtotal: ending.subtotal,
      supported_subset_estimate: nil, gross_eligible: group.gross_eligible, eligible_deductions: group.eligible_deductions,
      net_zakatable: group.net_zakatable, nisab: end_nisab, rate: policy&.rate, estimated_amount: estimate, confirmed_due_amount: nil,
      anniversary: input.eligibility.lunar_anniversary, coverage: input.history.coverage, groups: [ group ].freeze,
      breakdown: ending.rows, warnings: input.warnings, reason_codes: reasons, sync_state: input.sync_state)
    Contract.freeze_snapshot(result)
  end

  private
    SnapshotTotal = Data.define(:rows, :subtotal, :gross, :deductions, :net, :reasons)

    def summarize(items, liabilities, date, currency, policy)
      duplicate_items = duplicates(items) { |item| [ item.source_key, item.component_key ] }
      duplicate_debts = duplicates(liabilities, &:obligation_key)
      assets = items.map do |item|
        treatment, amount, reasons = classify(item, currency)
        treatment, amount, reasons = :review, nil, [ :duplicate_component ] if duplicate_items.include?([ item.source_key, item.component_key ])
        treatment, amount, reasons = :review, nil, [ :invalid_input ] if item.as_of != date
        asset_row(item, treatment, amount, reasons)
      end
      debts = liabilities.map do |debt|
        treatment, amount, reasons = deduct(debt, currency, policy)
        treatment, amount, reasons = :review, nil, [ :duplicate_obligation ] if duplicate_debts.include?(debt.obligation_key)
        treatment, amount, reasons = :review, nil, [ :invalid_input ] if debt.as_of != date
        debt_row(debt, treatment, amount, reasons)
      end
      known = assets.filter_map { |row| row.included_amount if row.treatment == :included }
      gross = known.sum(ZERO)
      deductions = debts.filter_map(&:included_amount).sum(ZERO)
      rows = (assets + debts).freeze
      SnapshotTotal.new(rows:, subtotal: (gross unless known.empty?), gross:, deductions:, net: [ gross - deductions, ZERO ].max,
        reasons: rows.select { |row| row.treatment == :review }.flat_map(&:reason_codes).uniq.freeze)
    end

    def duplicates(rows, &key)
      rows.map(&key).tally.select { |_, count| count > 1 }.keys.to_set
    end

    def classify(item, currency)
      share = Contract.decimal(item.ownership_share)
      confirmed = item.evidence.any? { |fact| fact.kind == :user_confirmation && fact.effective_on == item.as_of }
      if confirmed && item.ownership_state == "third_party" && share == ZERO
        return [ :excluded, ZERO, [ :third_party_excluded ] ]
      end
      owned = confirmed && ((item.ownership_state == "confirmed" && share == ONE) ||
        (item.ownership_state == "joint_confirmed" && share && share > ZERO && share < ONE))
      return [ :review, nil, item.issues + [ :ownership_unknown ] ] unless owned

      excluded = Zakat::ReasonCodes::PURPOSE_EXCLUSIONS[[ item.purpose, item.classification ]]
      if excluded && item.component_key == "asset_value" && %w[Property Vehicle OtherAsset].include?(item.source_type)
        return [ :excluded, ZERO, [ excluded ] ]
      end
      unless item.component_key == "cash" && %w[Depository Investment].include?(item.source_type) &&
          item.classification == "monetary_cash" && item.purpose == "owned_savings"
        reason = item.purpose == "unknown" ? :purpose_unknown : :category_unsupported
        return [ :review, nil, (item.issues + [ reason ]).uniq ]
      end
      return [ :review, nil, item.issues.presence || [ :source_quality_unverified ] ] unless item.data_state == :usable

      amount = Contract.decimal(item.normalized_amount)
      source = Contract.decimal(item.source_amount)
      rate = validated_rate(item.fx, item.as_of, item.original_currency, currency)
      exclusions = exclusion_values(item.normalized_owned_exclusions)
      original = exclusion_values(item.confirmed_owned_exclusions)
      return [ :review, nil, [ :invalid_input ] ] unless amount && source && rate && exclusions && original &&
        amount == source * rate && original.zip(exclusions).all? { |value, normalized| value * rate == normalized } &&
        original.sum <= source * share && exclusions.sum <= amount * share
      return [ :review, nil, [ :policy_unapproved ] ] if original.last.positive?

      reasons = [ :cash_included ]
      reasons << :owned_exclusion_applied if exclusions.sum.positive?
      [ :included, amount * share - exclusions.sum, reasons ]
    end

    def exclusion_values(values)
      amounts = Contract::EXCLUSIONS.keys.map { |key| Contract.decimal(values&.fetch(key, nil)) }
      amounts if amounts.all? { |amount| amount && amount >= ZERO }
    end

    def deduct(debt, currency, policy)
      return [ :review, nil, debt.issues.presence || [ :debt_unverified ] ] unless debt.data_state == :usable
      principal = Contract.decimal(debt.remaining_principal)
      return [ :excluded, ZERO, [ :debt_already_settled ] ] if principal == ZERO && !debt.confirmed_eligible_amount&.positive?
      return [ :review, nil, [ :debt_policy_unapproved ] ] unless policy&.debt_treatment == :confirmed_principal &&
        [ debt.policy_id, debt.rule_version ] == [ policy.id, policy.version ]

      share = Contract.decimal(debt.ownership_share)
      attributable = Contract.decimal(debt.remaining_attributable_principal)
      eligible = Contract.decimal(debt.confirmed_eligible_amount)
      normalized = Contract.decimal(debt.normalized_eligible_amount)
      rate = validated_rate(debt.fx, debt.as_of, debt.currency, currency)
      evidence = debt.evidence.any? { |fact| fact.kind == :user_confirmation && fact.effective_on == debt.as_of && fact.reference.present? }
      valid = evidence && principal && principal >= ZERO && share&.between?(ZERO, ONE) &&
        attributable&.between?(ZERO, principal * share) && eligible&.between?(ZERO, attributable) &&
        rate && normalized == eligible * rate
      return [ :review, nil, [ :debt_unverified ] ] unless valid

      [ :included, normalized, [] ]
    end

    def asset_row(item, treatment, amount, reasons)
      rule = item.component_key == "cash" ? "R01" : "R04"
      Contract::Breakdown.new(source_key: item.source_key, component_key: item.component_key, as_of: item.as_of,
        original_currency: item.original_currency, source_amount: item.source_amount, ownership_share: item.ownership_share,
        normalized_component: item.normalized_amount, exclusions_or_deduction: item.normalized_owned_exclusions,
        included_amount: amount, classification: item.classification, treatment:, reason_codes: reasons.freeze, rule:,
        fx: item.fx, evidence: item.evidence, data_state: item.data_state)
    end

    def debt_row(debt, treatment, amount, reasons)
      Contract::Breakdown.new(source_key: debt.source_key, component_key: "debt", as_of: debt.as_of,
        original_currency: debt.currency, source_amount: debt.remaining_principal, ownership_share: debt.ownership_share,
        normalized_component: nil, exclusions_or_deduction: amount, included_amount: amount, classification: "liability",
        treatment:, reason_codes: reasons.freeze, rule: "R06", fx: debt.fx, evidence: debt.evidence, data_state: debt.data_state)
    end

    def threshold(input, policy, date)
      facts = input.threshold_facts.select { |fact| fact.as_of == date }
      return unless facts.one? && facts.first.basis == policy.nisab_basis && facts.first.issues.empty?

      amounts = policy.required_metals.filter_map do |metal|
        quotes = facts.first.quotes.select { |quote| quote.metal == metal }
        next unless quotes.one?

        quote = quotes.first
        price = Contract.decimal(quote.price_per_gram)
        normalized = Contract.decimal(quote.normalized_price_per_gram)
        rate = validated_rate(quote.fx, date, quote.currency, input.currency)
        next unless quote.data_state == :usable && quote.quoted_on == date && price&.positive? &&
          rate && normalized == price * rate

        normalized * Contract.decimal(policy.weights.fetch(metal))
      end
      amounts.min if amounts.size == policy.required_metals.size
    end

    def validated_rate(fx, date, from, to)
      return unless fx&.validation == :valid && fx.requested_on == date && fx.quoted_on == date && fx.from == from && fx.to == to

      rate = Contract.decimal(fx.rate)
      if from == to
        rate if fx.kind == :identity && rate == ONE
      elsif fx.kind == :stored && fx.row_id && rate&.positive?
        rate
      end
    end

    def review_reasons(input, policy, start, starting, ending, start_nisab, end_nisab)
      eligibility = input.eligibility
      reasons = ending.reasons + (starting&.reasons || []) + input.history.contradictions + eligibility.contradictions
      reasons << :invalid_input unless input.contract_version == Contract::VERSION && input.assessment_date <= input.requested_date
      reasons << :policy_unapproved unless policy
      reasons << :source_changed unless input.sync_state.coherent
      sync_reason = { updating: :sync_pending, failed: :sync_failed, stale: :sync_stale }[input.sync_state.state]
      reasons << sync_reason if sync_reason
      reasons << :capacity_unknown unless %w[confirmed_eligible confirmed_not_eligible].include?(eligibility.capacity) &&
        %w[confirmed_eligible confirmed_not_eligible].include?(start&.capacity)
      valid_period = start && eligibility.hawl_start == start.date && eligibility.lunar_anniversary &&
        [ 354, 355 ].include?((eligibility.lunar_anniversary - start.date).to_i) &&
        input.assessment_date == [ input.requested_date, eligibility.lunar_anniversary ].min && start.date <= input.assessment_date
      reasons << :hawl_unknown unless valid_period && %w[confirmed_no_depletion confirmed_depletion].include?(eligibility.continuity)
      reasons << :historical_coverage_missing unless start && input.history.coverage.state.in?(%i[verified user_confirmed]) &&
        start.inventory_complete == true && eligibility.inventory_complete == true
      reasons << :debt_unverified unless start&.liability_inventory_confirmed == true && input.liability_inventory_confirmed == true
      threshold_missing = if policy
        !start_nisab || !end_nisab
      else
        input.threshold_facts.any? { |fact| fact.issues.any? }
      end
      reasons << :threshold_missing if threshold_missing
      if eligibility.continuity == "confirmed_no_depletion" && eligibility.inventory_complete == true &&
          starting&.gross&.positive? && ending.gross.zero? && ending.reasons.empty?
        reasons << :continuity_contradicted
      end
      reasons.uniq
    end

    def eligibility(input, start, ending, start_nisab, end_nisab, policy)
      facts = input.eligibility
      if facts.capacity == "confirmed_not_eligible" || input.history.start_snapshot.capacity == "confirmed_not_eligible"
        return [ :not_eligible, ZERO, :capacity_not_eligible ]
      end
      return [ :not_eligible, ZERO, :complete_depletion ] if facts.continuity == "confirmed_depletion"
      return [ :below_nisab, ZERO, :nisab_not_met ] if start.net < start_nisab

      if input.assessment_date < facts.lunar_anniversary
        projected = ending.net >= end_nisab ? ending.net * policy.rate : ZERO
        return [ :hawl_in_progress, projected, :hawl_in_progress ]
      end
      return [ :below_nisab, ZERO, :nisab_not_met ] if ending.net < end_nisab

      [ :eligible, ending.net * policy.rate, nil ]
    end
end
