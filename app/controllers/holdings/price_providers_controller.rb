class Holdings::PriceProvidersController < ApplicationController
  before_action :set_holding
  before_action :require_holding_write_permission!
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
    def set_holding
      @holding = Current.family.holdings
                   .joins(:account)
                   .merge(Account.accessible_by(Current.user))
                   .find(params[:holding_id])
    end

    def require_holding_write_permission!
      require_account_permission!(@holding.account)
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

    # The modal's form submits inside the modal frame; a turbo-stream
    # redirect visits the account page instead of looking for that frame.
    def redirect_to_holdings_tab
      url = account_path(@holding.account, tab: "holdings")

      respond_to do |format|
        format.html { redirect_to url }
        format.turbo_stream { render turbo_stream: turbo_stream.action(:redirect, url) }
      end
    end
end
