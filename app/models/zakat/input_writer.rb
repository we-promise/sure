class Zakat::InputWriter
  class StaleRevision < StandardError; end
  class Forbidden < StandardError; end

  DATE_FIELDS = %i[currency capacity_status hawl_start_on lunar_anniversary_on continuity_status inventory_complete
    no_other_qualifying_debts gold_price_per_gram gold_quote_on gold_quote_currency gold_quote_source
    silver_price_per_gram silver_quote_on silver_quote_currency silver_quote_source].freeze
  ASSET_FIELDS = %i[purpose ownership_status ownership_share entrusted_amount prohibited_remaining_amount
    other_approved_exclusion_amount].freeze
  DEBT_FIELDS = %i[ownership_share remaining_attributable_principal eligible_principal evidence_reference].freeze

  def initialize(user:, as_of:, revision:, observed_at: Time.current)
    @user = user
    @as_of = as_of
    @revision = revision.to_s
    @observed_at = observed_at
  end

  def save_date(attributes)
    attributes = checked_attributes(attributes, DATE_FIELDS)
    write do |profile|
      policy = Zakat::Policy.current
      input = profile.date_inputs.find_or_initialize_by(as_of: @as_of)
      input.update!(attributes.merge(confirmed_at: @observed_at, policy_id: policy&.id, rule_version: policy&.version))
      profile.reporting_currency = input.currency if @as_of == Date.current || profile.reporting_currency.nil?
    end
  end

  def save_asset(account_id, attributes)
    account = authorized_account(account_id)
    component = Zakat::AssetInput.component_for(account)
    raise ActiveRecord::RecordNotFound unless component

    attributes = checked_attributes(attributes, ASSET_FIELDS)
    share = case attributes[:ownership_status]
    when "confirmed" then Zakat::Contract::ONE
    when "third_party" then Zakat::Contract::ZERO
    else attributes[:ownership_share]
    end
    write do |profile|
      input = profile.asset_inputs.find_or_initialize_by(account: account, component_key: component, as_of: @as_of)
      input.update!(attributes.merge(currency: account.currency, confirmed_at: @observed_at, ownership_share: share,
        classification: Zakat::Contract::PURPOSE_CLASSIFICATIONS.fetch(attributes[:purpose], "unknown")))
    end
  end

  def save_debt(account_id, attributes)
    account = authorized_account(account_id)
    raise ActiveRecord::RecordNotFound unless account.liability? && Zakat::Contract::LIABILITY_TYPES.include?(account.accountable_type)

    attributes = checked_attributes(attributes, DEBT_FIELDS)
    write do |profile|
      policy = Zakat::Policy.current
      input = profile.debt_inputs.find_or_initialize_by(account: account, as_of: @as_of)
      input.update!(attributes.merge(currency: account.currency, confirmed_at: @observed_at,
        policy_id: policy&.id, rule_version: policy&.version))
    end
  end

  private
    def authorize_user!
      raise Forbidden unless @user && !@user.guest? && (!Current.user || Current.user == @user)
    end

    def authorized_account(id)
      authorize_user!
      @user.accessible_accounts.historical.find(id)
    end

    def checked_attributes(attributes, fields)
      attributes = attributes.to_h.symbolize_keys
      raise ArgumentError unless (attributes.keys - fields).empty?

      attributes.transform_values { |value| value == "" ? nil : value }
    end

    def write
      authorize_user!
      raise ArgumentError unless @as_of.is_a?(Date) && @as_of <= Date.current

      Zakat::Profile.transaction do
        profile = Zakat::Profile.find_or_create_by!(user: @user)
        profile.lock!
        raise StaleRevision unless @revision == profile.input_revision.to_s

        yield profile
        profile.input_revision += 1
        profile.save!
      end
    end
end
