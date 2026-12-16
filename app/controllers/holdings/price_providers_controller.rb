class Holdings::PriceProvidersController < ApplicationController
  include HoldingScoped

  before_action :set_holding
  before_action :require_holding_write_permission!
  before_action :refuse_cash!
  before_action :set_providers

  def edit
  end

  def update
    parsed = Security.parse_combobox_id(params[:security_id])

    if parsed[:ticker].blank? || parsed[:price_provider] != @provider
      @error = t(".listing_required", provider: provider_name(@provider))
      return render :edit, status: :unprocessable_entity
    end

    switch = Security::ProviderSwitch.new(
      @holding.security,
      ticker: parsed[:ticker],
      exchange_operating_mic: parsed[:exchange_operating_mic],
      provider: @provider,
      user: Current.user
    )

    if switch.save
      flash[:notice] = t(".success", name: @holding.name, provider: provider_name(@provider))
      redirect_to_holdings_tab
    else
      @error = t(".errors.#{switch.error}", name: @holding.name, provider: provider_name(@provider))
      render :edit, status: :unprocessable_entity
    end
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { holding_id: @holding.id, action: "switch_price_provider" })
    @error = t(".errors.failed")
    render :edit, status: :unprocessable_entity
  end

  private
    # A cash position has no market price. The drawer does not offer the
    # switch for one, but these actions can be requested directly.
    def refuse_cash!
      return unless @holding.security.cash?

      flash[:alert] = t("holdings.price_providers.update.errors.cash")
      redirect_to_holdings_tab
    end

    # The enabled providers other than the one already pricing the security,
    # and the one picked, which defaults to the first of them.
    def set_providers
      @current_provider = @holding.security.pricing_provider_key
      @providers = Security.switchable_price_providers - [ @current_provider ]
      @provider = params[:provider].presence_in(@providers) || @providers.first
    end

    def provider_name(key)
      helpers.price_provider_name(key)
    end
end
