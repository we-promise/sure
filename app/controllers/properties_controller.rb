class PropertiesController < ApplicationController
  include AccountableResource, StreamExtensions

  before_action :set_property, only: [ :balances, :address, :update_balances, :update_address, :refresh_valuation, :link_valuation ]
  before_action :require_property_write_permission!, only: [ :update_balances, :update_address, :refresh_valuation, :link_valuation ]

  helper_method :avm_provider_class, :purchase_value

  def new
    @account = Current.family.accounts.build(accountable: Property.new)
    @avm_providers = configured_avm_providers
  end

  def create
    return create_via_avm_provider if params[:avm_provider].present?

    @account = Current.family.accounts.create!(
      property_params.merge(
        balance: 0,
        status: "draft",
        owner: Current.user,
        currency: property_params[:currency].presence || Current.family.currency
      )
    )
    # Details typed into the manual wizard are user-set, so a later AVM link
    # sends the user's area rather than deferring to the provider's record.
    @account.accountable.lock_saved_attributes!
    @account.auto_share_with_family! if Current.family.share_all_by_default?

    redirect_to balances_property_path(@account)
  end

  def update
    if @account.update(property_params)
      @account.accountable.lock_saved_attributes!
      @success_message = "Property details updated successfully."

      if @account.active?
        render :edit
      else
        redirect_to balances_property_path(@account)
      end
    else
      @error_message = "Unable to update property details."
      render :edit, status: :unprocessable_entity
    end
  end

  def edit
  end

  def balances
  end

  def update_balances
    if balance_params[:currency].present? && !known_currency?(balance_params[:currency])
      return render_balances_error(t(".invalid_currency"))
    end

    if @account.draft? && !purchase_value.valid_date?
      return render_balances_error(t(".invalid_purchase_date"))
    end

    result = nil
    Account.transaction do
      @account.update!(currency: balance_params[:currency]) if balance_params[:currency].present?
      result = if @account.draft?
        purchase_value.save(balance_params[:balance].to_d)
      else
        @account.set_current_balance(balance_params[:balance].to_d)
      end
      raise ActiveRecord::Rollback unless result.success?
    end

    if result&.success?
      @success_message = "Balance updated successfully."

      if @account.active?
        render :balances
      else
        redirect_to address_property_path(@account)
      end
    else
      render_balances_error(result&.error)
    end
  end

  # Manual refresh bypasses the provider's automatic refresh interval (e.g.
  # Chimnie's monthly cadence) but still counts against its request budget.
  def refresh_valuation
    unless @property.avm_provider.present?
      redirect_back_or_to account_path(@account), alert: t(".not_linked") and return
    end

    unless configured_avm_providers.map(&:to_s).include?(@property.avm_provider)
      provider_name = t("properties.avm_providers.#{@property.avm_provider}")
      alert = @property.avm_provider == "dvf" ? t(".not_enabled", provider: provider_name) : t(".not_configured", provider: provider_name)
      redirect_back_or_to account_path(@account), alert: alert and return
    end

    SyncPropertyValuationsJob.perform_later(property_id: @property.id, force: true)
    redirect_back_or_to account_path(@account), notice: t(".queued")
  end

  # Links a manually created property to an AVM provider so its value is
  # refreshed automatically. The first valuation runs during the request and
  # the link is only kept if it succeeds.
  def link_valuation
    provider_key = params[:avm_provider].to_s

    unless configured_avm_providers.map(&:to_s).include?(provider_key) && @property.avm_linkable?(provider_key)
      redirect_back_or_to account_path(@account), alert: t(".not_linkable") and return
    end

    provider_name = t("properties.avm_providers.#{provider_key}")
    if @property.link_avm_provider!(provider_key)
      redirect_back_or_to account_path(@account), notice: t(".linked", provider: provider_name)
    else
      redirect_back_or_to account_path(@account), alert: t(".link_failed", provider: provider_name)
    end
  end

  def address
    @property = @account.property
    @property.address ||= Address.new
  end

  def update_address
    if @account.property.update(address_params)
      if @account.draft?
        @account.activate!

        # The property setup wizard (create → balances → address) is multi-step,
        # so the original `?return_to=` only survives in the session (captured by
        # StoreLocation), not as a threaded form param. Honor it on completion so
        # flows like the savings-goals "Add an account" CTA land back where they
        # started instead of on the account page. Sanitized + consumed: the
        # turbo_stream branch below isn't covered by Rails' redirect host-guard,
        # so an unsafe value must not reach stream_redirect_to.
        return_path = safe_return_to(session.delete(:return_to)) || account_path(@account)

        respond_to do |format|
          format.html { redirect_to return_path }
          format.turbo_stream { stream_redirect_to return_path }
        end
      else
        @success_message = "Address updated successfully."
        render :address
      end
    else
      @error_message = "Unable to update address. Please check the required fields."
      render :address, status: :unprocessable_entity
    end
  end

  private
    def create_via_avm_provider
      @avm_providers = configured_avm_providers
      provider_key = params[:avm_provider].to_s

      unless @avm_providers.map(&:to_s).include?(provider_key)
        redirect_to new_property_path, alert: t("providers.property_valuation.not_configured") and return
      end

      if params[:avm_step] == "confirm"
        # The signed token proves the lookup step actually ran (and spent its
        # provider request) — a direct confirm POST with fabricated data
        # would otherwise create provider-linked properties that the daily
        # refresh job then spends quota on. Everything is rebuilt from the
        # token payload, so nothing user-editable is trusted.
        payload = verify_avm_preview_token!

        importer = Property::AvmImport.new(
          family: Current.family,
          owner: Current.user,
          provider_key: payload["provider_key"],
          name: payload["name"],
          address_attributes: payload["address"].symbolize_keys,
          external_id: payload["external_id"],
          **(payload["property"] || {}).symbolize_keys
        )

        @account = importer.create_account(avm_data_from_payload(payload))

        # The provider lookup fills in what the manual wizard's balance and
        # address steps would have collected, so the account is complete —
        # land on the account page (or the flow that initiated the wizard).
        return_path = safe_return_to(session.delete(:return_to)) || account_path(@account)

        respond_to do |format|
          format.html { redirect_to return_path }
          format.turbo_stream { stream_redirect_to return_path }
        end
      else
        # Step 1: spend one provider request, then show the fetched data for
        # review before anything is created.
        importer = Property::AvmImport.new(
          family: Current.family,
          owner: Current.user,
          provider_key: provider_key,
          name: params.dig(:account, :name),
          address_attributes: avm_address_params.to_h.symbolize_keys,
          external_id: avm_external_id_param,
          **avm_property_params
        )

        @avm_preview = importer.lookup
        @avm_preview_token = avm_preview_verifier.generate(
          {
            "provider_key" => provider_key,
            "name" => params.dig(:account, :name),
            "address" => avm_address_params.to_h,
            "external_id" => avm_external_id_param,
            "property" => avm_property_params.stringify_keys,
            "data" => @avm_preview.to_h.transform_values(&:to_s)
          },
          expires_in: 1.hour,
          purpose: avm_preview_token_purpose
        )
        @avm_provider_key = provider_key
        @account = Current.family.accounts.build(name: params.dig(:account, :name), accountable: Property.new)
        @avm_address = Address.new(avm_address_params.to_h)
        render :new
      end
    rescue Property::AvmImport::Error => error
      @avm_provider_key = provider_key
      @error_message = error.message
      @account = Current.family.accounts.build(name: params.dig(:account, :name), accountable: Property.new)
      # The confirm step doesn't resubmit the address fields, so build
      # defensively — an expired token re-renders an empty lookup form.
      @avm_address = Address.new(params.dig(:account, :address)&.permit(:line1, :locality, :region, :postal_code)&.to_h || {})
      @avm_external_id = avm_external_id_param
      @avm_property = Property.new(avm_property_params.slice(:area_value, :area_unit).merge(subtype: avm_property_params[:property_type]))
      render :new, status: :unprocessable_entity
    end

    def avm_address_params
      params.require(:account).require(:address).permit(:line1, :locality, :region, :postal_code)
    end

    # Provider-side property identifier (e.g. a UK UPRN), for providers that
    # look properties up by ID rather than address.
    def avm_external_id_param
      params.dig(:account, :property, :avm_external_id).to_s.strip.presence
    end

    # Living area and subtype, for providers that value from them rather than
    # from a record of the property (DVF).
    def avm_property_params
      property = params.dig(:account, :property)
      return {} unless property.respond_to?(:permit)

      permitted = property.permit(:area_value, :area_unit, :subtype)
      { area_value: permitted[:area_value], area_unit: permitted[:area_unit], property_type: permitted[:subtype] }.compact_blank
    end

    def avm_preview_verifier
      Rails.application.message_verifier(:avm_preview)
    end

    # Scoping the token's purpose to the family means a token minted in one
    # family's session can't be replayed to seed a property in another —
    # a purpose mismatch fails verification just like a bad signature.
    def avm_preview_token_purpose
      "avm_preview/family/#{Current.family.id}"
    end

    def verify_avm_preview_token!
      avm_preview_verifier.verify(params[:avm_preview_token].to_s, purpose: avm_preview_token_purpose)
    rescue ActiveSupport::MessageVerifier::InvalidSignature
      raise Property::AvmImport::Error.new(t("providers.property_valuation.preview_expired"))
    end

    # Rebuilds the valuation data from the signed preview payload (values
    # were stringified for serialization; blanks were nil).
    def avm_data_from_payload(payload)
      raw = payload["data"] || {}

      Provider::PropertyValuationConcept::PropertyValuation.new(
        valuation: raw["valuation"].to_d,
        currency: raw["currency"].presence || "USD",
        property_type: raw["property_type"].presence,
        year_built: raw["year_built"].presence&.to_i,
        area_value: raw["area_value"].presence&.to_i,
        area_unit: raw["area_unit"].presence || "sqft",
        external_id: raw["external_id"].presence,
        valuation_low: raw["valuation_low"].presence&.to_d,
        valuation_high: raw["valuation_high"].presence&.to_d,
        confidence: raw["confidence"].presence
      )
    end

    # Lets the lookup form adapt to what the provider needs (e.g. a UPRN
    # instead of a full US address).
    def avm_provider_class(key)
      Provider::PropertyValuationConcept.provider_class(key)
    end

    def configured_avm_providers
      registry = Provider::Registry.for_concept(:property_valuations)
      registry.provider_keys.select { |key| registry.get_provider(key).present? }
    end

    def balance_params
      params.require(:account).permit(:balance, :currency, :purchase_date)
    end

    def purchase_value
      @purchase_value ||= Property::PurchaseValue.new(
        @account, date: (balance_params[:purchase_date] if params[:account].is_a?(ActionController::Parameters))
      )
    end

    # Re-renders the value step with what the user typed, not the saved value.
    # A currency the app doesn't know is left out, since the form can't render it.
    def render_balances_error(message)
      submitted = balance_params.slice(:balance, :currency).compact_blank
      submitted.delete(:currency) unless known_currency?(submitted[:currency])
      @account.assign_attributes(submitted)
      @submitted_balance = submitted.key?(:balance)
      @error_message = message
      render :balances, status: :unprocessable_entity
    end

    def known_currency?(code)
      Money::Currency.all.key?(code.to_s.downcase)
    end

    def address_params
      params.require(:property)
            .permit(address_attributes: [ :line1, :line2, :locality, :region, :country, :postal_code ])
    end

    def property_params
      params.require(:account)
            .permit(
              :name,
              :currency,
              :accountable_type,
              :institution_name,
              :institution_domain,
              :notes,
              accountable_attributes: [ :id, :subtype, :year_built, :area_unit, :area_value, :cost_tag_id ]
            )
    end

    def set_property
      @account = accessible_accounts.find(params[:id])
      @property = @account.property
    end

    def require_property_write_permission!
      require_account_permission!(@account)
    end
end
