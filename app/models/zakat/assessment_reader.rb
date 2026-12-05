class Zakat::AssessmentReader
  Contract = Zakat::Contract

  def initialize(user:, requested_date:, observed_at: Time.current)
    raise ArgumentError unless user && (!Current.user || Current.user == user)

    @user = user
    @requested_date = Contract.date(requested_date)
    @observed_at = observed_at
    @zone = user.family.resolved_time_zone
    today = observed_at.in_time_zone(@zone).to_date
    raise ArgumentError unless @requested_date && @requested_date <= today && @requested_date >= today - 30.years
  end

  def call
    ActiveRecord::Base.uncached { read_assessment }
  end

  private
    def accounts_scope
      @user.accessible_accounts.historical
    end

    def read_assessment
      @profile = Zakat::Profile.find_by(user: @user)
      @accounts = accounts_scope.order(:id).to_a
      @ids = @accounts.map(&:id)
      @revision = @profile&.input_revision || 0
      @date_inputs = @profile&.date_inputs
      requested = date_input(@requested_date)
      anniversary = requested&.lunar_anniversary_on
      assessment_date = anniversary ? [ @requested_date, anniversary ].min : @requested_date
      ending = assessment_date == @requested_date ? requested : date_input(assessment_date)
      start_date = requested&.hawl_start_on
      starting = date_input(start_date)
      dates = [ assessment_date, start_date ].compact.uniq
      @currency = ending&.currency || @user.family.currency
      @policy = Zakat::Policy.resolve(ending&.policy_id, ending&.rule_version)

      before = fingerprint(dates)
      @quality = Zakat::SourceQuality.new(accounts: @accounts, dates: dates, observed_at: @observed_at)
      @fx = Zakat::FxReader.new(dates: dates, target: @currency)
      @balances = Balance.where(account_id: @ids, date: dates).index_by { |balance| [ balance.account_id, balance.date, balance.currency ] }
      @assets = @profile ? @profile.asset_inputs.where(account_id: @ids, as_of: dates).index_by { |item| [ item.account_id, item.as_of ] } : {}
      @debts = @profile ? @profile.debt_inputs.where(account_id: @ids, as_of: dates).index_by { |item| [ item.account_id, item.as_of ] } : {}

      start_snapshot = snapshot(start_date, starting) if starting
      end_snapshot = snapshot(assessment_date, ending)
      contradictions = period_contradictions(requested, ending, start_date, assessment_date)
      continuity = ending&.continuity_status || "unknown"
      coverage = Contract::Coverage.new(state: coverage_state(starting, continuity, contradictions), from: start_date,
        to: assessment_date, missing_facts: (starting ? [] : [ :historical_coverage_missing ]).freeze,
        provenance: confirmation(ending))
      history = Contract::History.new(start_snapshot:, end_snapshot: nil, coverage:,
        confirmations: confirmation(ending), contradictions: contradictions.freeze)
      eligibility = Contract::Eligibility.new(capacity: end_snapshot.capacity, hawl_start: start_date,
        lunar_anniversary: anniversary, continuity:, evidence: confirmation(ending), contradictions: contradictions.freeze,
        inventory_complete: ending&.inventory_complete)
      thresholds = dates.map { |date| threshold_fact(date, date == assessment_date ? ending : starting) }.freeze
      sync_evidence = @accounts.map { |account| @quality.sync_evidence(account) }.freeze
      coherent = @revision == current_revision && @ids == accounts_scope.order(:id).pluck(:id) && before == fingerprint(dates)
      state = sync_state(sync_evidence, coherent, before)

      input = Contract::AssessmentInput.new(contract_version: Contract::VERSION, requested_date: @requested_date, assessment_date:,
        observed_at: @observed_at.to_time.getutc, timezone: @zone.tzinfo.identifier, currency: @currency, policy_id: ending&.policy_id,
        rule_version: ending&.rule_version, policy: @policy, eligibility:, threshold_facts: coherent ? thresholds : [].freeze,
        items: coherent ? end_snapshot.items : [].freeze, liabilities: coherent ? end_snapshot.liabilities : [].freeze,
        liability_inventory_confirmed: ending&.no_other_qualifying_debts,
        history: coherent ? history : history.with(start_snapshot: nil), sync_state: state, warnings: [].freeze,
        input_revision: @revision)
      Contract.freeze_snapshot(input)
    end

    def date_input(date)
      @date_inputs&.find_by(as_of: date, confirmed_at: ..@observed_at) if date
    end

    def current_revision
      Zakat::Profile.where(user: @user).pick(:input_revision) || 0
    end

    def fingerprint(dates)
      balances = Balance.where(account_id: @ids, date: dates)
      entries = Entry.where(account_id: @ids, date: ..dates.max)
      holdings = Holding.where(account_id: @ids, date: ..dates.max)
      rates = ExchangeRate.where(date: dates, to_currency: @currency)
      syncs = Sync.where(syncable_type: "Account", syncable_id: @ids)
      Digest::SHA256.hexdigest([ current_revision, accounts_scope.order(:id).pluck(:id, :updated_at, :status),
        *[ balances, entries, holdings, rates, syncs ].map { |scope| [ scope.count, scope.maximum(:updated_at) ] } ].to_json)
    end

    def sync_state(evidence, coherent, fingerprint)
      states = evidence.map(&:latest_state)
      state = if !coherent || states.include?(:stale)
        :stale
      elsif states.intersect?(%i[pending syncing])
        :updating
      elsif states.include?(:failed)
        :failed
      elsif states.include?(:unknown)
        :unknown
      else
        :ready
      end
      Contract::SyncState.new(state:, coherent:, authorized_accounts: coherent ? evidence : [].freeze, read_fingerprint: fingerprint)
    end

    def period_contradictions(period, ending, start_date, assessment_date)
      return [] unless start_date && period
      return [ :continuity_contradicted ] if ending&.hawl_start_on &&
        [ ending.hawl_start_on, ending.lunar_anniversary_on ] != [ start_date, period.lunar_anniversary_on ]
      return [] unless ending&.continuity_status == "confirmed_no_depletion"
      return [] unless @date_inputs.where(as_of: (start_date + 1)..assessment_date, hawl_start_on: start_date,
        confirmed_at: ..@observed_at, continuity_status: "confirmed_depletion").exists?

      [ :continuity_contradicted ]
    end

    def coverage_state(starting, continuity, contradictions)
      return :contradicted if contradictions.any?
      return :incomplete unless starting && continuity != "unknown"

      :user_confirmed
    end

    def snapshot(date, input)
      items = []
      liabilities = []
      @accounts.each do |account|
        balance = @balances[[ account.id, date, account.currency ]]
        issues = @quality.balance_issues(account, balance, date)
        if account.liability?
          liabilities << liability(account, date, balance, issues)
        else
          component = Zakat::AssetInput.component_for(account) || "asset_value"
          investment = account.accountable_type == "Investment"
          cash_issues = if investment && !@quality.investment_cash_separable?(account, balance, date)
            issues + [ :holding_observation_stale ]
          else
            issues
          end
          items << item(account, date, balance, component, cash_issues, @assets[[ account.id, date ]])
          if investment && @quality.holding_exposure?(account, balance, date)
            items << item(account, date, balance, "holdings", issues + [ :category_unsupported ], nil)
          end
        end
      end
      Contract::Endpoint.new(date:, items: items.freeze, liabilities: liabilities.freeze,
        liability_inventory_confirmed: input&.no_other_qualifying_debts, threshold_as_of: date,
        capacity: input&.capacity_status || "unknown", evidence: confirmation(input), inventory_complete: input&.inventory_complete)
    end

    def item(account, date, balance, component, issues, annotation)
      annotation = nil unless annotation&.confirmed_at && annotation.confirmed_at <= @observed_at && annotation.component_key == component
      raw_amount = case component
      when "cash" then balance&.end_cash_balance
      when "holdings" then balance&.end_non_cash_balance
      else balance&.end_balance
      end
      amount = Contract.decimal(raw_amount)
      currency = balance&.currency || account.currency
      fx = @fx.call(from: currency, on: date)
      issues = valuation_issues(issues, amount, fx, annotation, currency)
      issues << :invalid_input if raw_amount && amount.nil?
      exclusions = Contract::EXCLUSIONS.transform_values { |attribute| annotation&.public_send(attribute) }.freeze
      normalized_exclusions = exclusions.transform_values { |value| @fx.convert(value, fx) }.freeze
      classification = annotation&.classification || "unknown"
      Contract::Item.new(source_key: account.id, component_key: component, source_type: account.accountable_type,
        as_of: date, source_observed_on: (balance&.date if issues.empty?), source_updated_at: balance&.updated_at, source_amount: amount,
        original_currency: currency, normalized_amount: @fx.convert(amount, fx), ownership_share: annotation&.ownership_share,
        confirmed_owned_exclusions: exclusions, normalized_owned_exclusions: normalized_exclusions, classification:,
        purpose: annotation&.purpose || "unknown", ownership_state: annotation&.ownership_status || "unknown", fx:,
        evidence: (balance_evidence(balance) + confirmation(annotation)).freeze, data_state: data_state(issues), issues: issues.freeze)
    end

    def liability(account, date, balance, issues)
      annotation = @debts[[ account.id, date ]]
      annotation = nil unless annotation&.confirmed_at && annotation.confirmed_at <= @observed_at
      currency = balance&.currency || account.currency
      fx = @fx.call(from: currency, on: date)
      amount = Contract.decimal(balance&.end_balance)
      issues = valuation_issues(issues, amount, fx, annotation, currency)
      issues << :invalid_input if balance && amount.nil?
      # Native liability balances provide a ceiling. A user's reference alone
      # does not establish how much of a positive balance is outstanding principal.
      evidence = confirmation(annotation, reference: annotation&.evidence_reference.presence)
      issues << :debt_unverified if amount&.positive?
      eligible = annotation&.eligible_principal
      Contract::Liability.new(source_key: account.id, obligation_key: account.id, as_of: date, currency:,
        ownership_share: annotation&.ownership_share, remaining_principal: amount,
        remaining_attributable_principal: annotation&.remaining_attributable_principal, confirmed_eligible_amount: eligible,
        normalized_eligible_amount: @fx.convert(eligible, fx), policy_id: annotation&.policy_id, rule_version: annotation&.rule_version,
        payment_links: [].freeze, fx:, evidence: (balance_evidence(balance) + evidence).freeze,
        data_state: data_state(issues), issues: issues.freeze)
    end

    def valuation_issues(issues, amount, fx, annotation, currency)
      issues = issues.dup
      issues << :invalid_input if amount&.negative? || (annotation && annotation.currency != currency)
      reason = { missing: :fx_missing, future: :fx_future, stale: :fx_stale, invalid: :fx_invalid }[fx.validation]
      issues << reason if reason
      issues
    end

    def data_state(issues)
      return :usable if issues.empty?
      return :missing if issues.include?(:missing_balance)
      return :stale if issues.intersect?(%i[sync_stale sync_pending anchor_date_mismatch holding_observation_stale fx_stale])
      return :unsupported if issues.include?(:category_unsupported)

      :needs_review
    end

    def threshold_fact(date, input)
      basis = @policy&.nisab_basis || :silver
      metals = basis == :lower_of_both ? %i[gold silver] : [ basis ]
      quotes = metals.filter_map do |metal|
        price = input&.public_send("#{metal}_price_per_gram")
        next unless price

        currency = input.public_send("#{metal}_quote_currency")
        quoted_on = input.public_send("#{metal}_quote_on")
        fx = @fx.call(from: currency, on: date)
        usable = quoted_on == date && fx.validation == :valid
        Contract::MetalQuote.new(metal:, price_per_gram: price, currency:, quoted_on:,
          normalized_price_per_gram: (@fx.convert(price, fx) if usable), fx:,
          evidence: confirmation(input, reference: input.public_send("#{metal}_quote_source")),
          data_state: usable ? :usable : :stale)
      end.freeze
      matches_policy = !@policy || [ input&.policy_id, input&.rule_version ] == [ @policy.id, @policy.version ]
      issues = matches_policy && quotes.size == metals.size && quotes.all? { |quote| quote.data_state == :usable } ? [] : [ :threshold_missing ]
      Contract::ThresholdFact.new(as_of: date, basis:, quotes:, issues: issues.freeze)
    end

    def confirmation(input, reference: nil)
      return [].freeze unless input&.confirmed_at

      [ Contract::Evidence.new(kind: :user_confirmation, source_key: @user.id, effective_on: input.as_of,
        observed_at: input.confirmed_at, reference:) ].freeze
    end

    def balance_evidence(balance)
      return [] unless balance

      [ Contract::Evidence.new(kind: :ledger, source_key: balance.id, effective_on: balance.date,
        observed_at: balance.updated_at, reference: "balances") ]
    end
end
