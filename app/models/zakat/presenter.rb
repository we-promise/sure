class Zakat::Presenter
  attr_reader :input, :result

  def initialize(user:, input:, result:)
    @input = input
    @result = result
    @user = user
    @profile = Zakat::Profile.find_by(user: user)
    @accounts = user.accessible_accounts.historical.order(:name, :id).index_by(&:id)
    @asset_inputs = metadata(@profile&.asset_inputs)
    @debt_inputs = metadata(@profile&.debt_inputs)
  end

  def changed?
    return true unless input.sync_state.coherent && input.input_revision == (@profile&.input_revision || 0)

    ids = input.sync_state.authorized_accounts.map(&:authorized_source_key).to_set
    current_ids = Account.uncached { @user.accessible_accounts.historical.pluck(:id).to_set }
    ids != @accounts.keys.to_set || ids != current_ids
  end

  def settings_confirmed?
    @profile&.date_inputs&.exists?(as_of: input.requested_date, confirmed_at: ..input.observed_at)
  end

  def rows
    result.breakdown
  end

  def account_name(row)
    @accounts.fetch(row.source_key).name
  end

  def reviewable_accounts
    @accounts.values.select { |account| Zakat::AssetInput.component_for(account) || debt?(account) }
  end

  def debt?(account)
    account.liability? && Zakat::Contract::LIABILITY_TYPES.include?(account.accountable_type)
  end

  def annotation(account)
    if debt?(account)
      @debt_inputs[account.id] || Zakat::DebtInput.new
    else
      @asset_inputs[account.id] || Zakat::AssetInput.new
    end
  end

  def purposes(account)
    case account.accountable_type
    when "Depository", "Investment" then %w[unknown owned_savings]
    when "Property", "Vehicle", "OtherAsset" then %w[unknown personal_use rental operating trade]
    else %w[unknown]
    end
  end

  def provisional_nisab(date)
    return if input.policy

    quote = input.threshold_facts.find { |fact| fact.as_of == date }&.quotes&.find { |entry| entry.metal == :silver }
    quote&.normalized_price_per_gram&.*(Zakat::Policy::PROPOSED_SILVER_GRAMS)
  end

  def threshold_amounts
    group = result.groups.first
    [ group.start_nisab || provisional_nisab(group.start_date), group.end_nisab || provisional_nisab(group.end_date) ]
  end

  def format_money(amount, currency = result.currency)
    return I18n.t("zakat.dashboard.unavailable") if amount.nil? || !Zakat::Contract.currency?(currency)

    money = Money.new(amount, currency)
    return money.format(precision: [ amount.scale, money.currency.default_precision ].max) unless input.policy

    precision = money.currency.default_precision
    rounded = amount.round(precision, input.policy.rounding)
    Money.new(rounded, currency).format(precision: precision)
  end

  private
    def metadata(relation)
      return {} unless relation

      relation.where(as_of: input.assessment_date, account_id: @accounts.keys).index_by(&:account_id)
    end
end
