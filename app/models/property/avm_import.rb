# Creates a property account from an AVM provider lookup in two steps:
# `lookup` spends one provider request to fetch the property's attributes
# (type, year built, area) and estimated value, which the user reviews on a
# preview screen; `create_account` then seeds the account from the confirmed
# data without a second request.
class Property::AvmImport
  Error = Class.new(StandardError)

  class HistoryImportError < Error
    attr_reader :date

    def initialize(message, date:)
      super(message)
      @date = date
    end
  end

  def initialize(family:, owner:, provider_key:, name:, address_attributes:, external_id: nil)
    @family = family
    @owner = owner
    @provider_key = provider_key.to_s
    @name = name
    @address_attributes = address_attributes
    @external_id = external_id.to_s.strip.presence
  end

  # Step 1: validates the inputs, then spends one provider request. Returns
  # the fetched Provider::PropertyValuationConcept::PropertyValuation.
  def lookup
    validate_inputs!

    provider = Provider::Registry.for_concept(:property_valuations).get_provider(provider_key)
    raise Error.new(I18n.t("providers.property_valuation.not_configured")) if provider.nil?

    lookup_params = {
      line1: address_attributes[:line1],
      locality: address_attributes[:locality],
      region: address_attributes[:region],
      postal_code: address_attributes[:postal_code]
    }
    lookup_params[:external_id] = external_id if provider_class.requires_external_id?
    lookup_params[:include_history] = true if provider_class.provides_valuation_history?

    response = provider.fetch_property_valuation(**lookup_params)
    raise Error.new(response.error.message) unless response.success?

    response.data
  end

  # Step 2: creates the active property account from the user-confirmed
  # valuation data. No provider request is made here. A repeated confirm of
  # the same preview resumes the account it already created.
  def create_account(data, preview_id:)
    validate_inputs!

    previewed_account = find_previewed_account(preview_id)
    return resume_previewed_account(previewed_account) if previewed_account

    account = nil
    Account.transaction do
      account = family.accounts.create!(
        name: name,
        balance: 0,
        currency: data.currency,
        status: "draft",
        owner: owner,
        accountable: Property.new(
          subtype: data.property_type,
          year_built: data.year_built,
          area_value: data.area_value,
          area_unit: data.area_unit,
          avm_provider: provider_key,
          avm_external_id: data.external_id.presence || external_id,
          avm_last_synced_on: Date.current,
          avm_preview_id: preview_id,
          # Each provider covers a single country, so the country isn't
          # collected in the lookup form.
          address_attributes: address_attributes.merge(country: provider_class.supported_country)
        )
      )

      result = account.set_current_balance(data.valuation)
      raise Error.new(result.error) unless result.success?
      valued_on = account.entries.valuations.maximum(:date)
      account.property.name_avm_valuation!(valued_on)
      backfill_valuation_history!(account, data.history, before: valued_on)

      account.activate!
      account.auto_share_with_family! if family.share_all_by_default?
    end

    account
  # Rescued here, after the transaction has rolled back, so the log entry is kept.
  rescue HistoryImportError => e
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "error",
      message: "Valuation history import failed: #{e.message}",
      source: self.class.name,
      provider_key: provider_key,
      family: family,
      user: owner,
      metadata: { date: e.date.iso8601, history_points: data.history.to_a.size }
    )
    raise Error.new(e.message)
  # A concurrent confirm of the same preview committed first.
  rescue ActiveRecord::RecordNotUnique
    previewed_account = find_previewed_account(preview_id) || raise
    resume_previewed_account(previewed_account)
  rescue ActiveRecord::RecordInvalid => e
    raise Error.new(e.record.errors.full_messages.to_sentence.presence || e.message)
  end

  private
    attr_reader :family, :owner, :provider_key, :name, :address_attributes, :external_id

    # Past values become dated reconciliations. The full account sync that
    # set_current_balance schedules runs after commit, so it covers them.
    # They are tagged as provider history so they never count as the
    # purchase value (Property#first_valuation_entry).
    # `before` is the current valuation's date, so a run that crosses
    # midnight cannot overwrite it with a history point.
    def backfill_valuation_history!(account, history, before:)
      reconciliations = Account::ReconciliationManager.new(account)

      history.to_a.each do |date, value|
        next unless date < before

        result = reconciliations.reconcile_balance(balance: value, date: date)
        raise HistoryImportError.new(result.error_message, date: date) unless result.success?

        account.property.name_avm_valuation!(date)
        account.entries.valuations.where(date: date).update_all(source: Property::AVM_HISTORY_SOURCE)
      end
    end

    def find_previewed_account(preview_id)
      family.accounts.find_by(accountable_type: "Property", accountable_id: Property.where(avm_preview_id: preview_id).select(:id))
    end

    # The sync joins the first confirm's sync, or starts one if its job never ran.
    def resume_previewed_account(account)
      raise Error.new(I18n.t("providers.property_valuation.preview_expired")) if account.pending_deletion?

      account.sync_later
      account
    end

    def provider_class
      @provider_class ||= Provider::PropertyValuationConcept.provider_class(provider_key) ||
        raise(Error.new(I18n.t("providers.property_valuation.not_configured")))
    end

    # The form marks these required, but a forged or JS-less submission can
    # bypass that — validate locally before spending a monthly-budget request
    # on a lookup that can't produce a property.
    def validate_inputs!
      return unless name.blank? || !provider_class.lookup_ready?(address_attributes, external_id)

      message_key = provider_class.supported_country == "GB" ? "missing_fields_gb" : "missing_fields"
      raise Error.new(I18n.t("providers.property_valuation.#{message_key}"))
    end
end
