class Zakat::MetalPricesController < ApplicationController
  include ZakatLocale

  before_action :require_admin!, only: %i[create destroy]

  def index
    @prices = Zakat::MetalPrice.where(family_id: [ nil, Current.family.id ])
                               .order(date: :desc, metal: :asc)
                               .limit(60)
    @metal_price = Zakat::MetalPrice.new(date: Date.current, currency: Current.family.currency)
  end

  # One manual price per family, metal, day and currency: entering the same
  # day again replaces it.
  def create
    attrs = metal_price_params
    @metal_price = Zakat::MetalPrice.find_or_initialize_by(
      family_id: Current.family.id, metal: attrs[:metal], date: attrs[:date],
      currency: attrs[:currency].presence || Current.family.currency
    )
    @metal_price.assign_attributes(price_per_gram: attrs[:price_per_gram], source: "manual")

    if @metal_price.save
      redirect_to zakat_metal_prices_path, notice: t(".created")
    else
      redirect_to zakat_metal_prices_path, alert: t(".error", error: @metal_price.errors.full_messages.to_sentence)
    end
  end

  def destroy
    Zakat::MetalPrice.where(family_id: Current.family.id).find(params[:id]).destroy!
    redirect_to zakat_metal_prices_path, notice: t(".deleted")
  end

  private
    def metal_price_params
      params.require(:zakat_metal_price).permit(:metal, :date, :price_per_gram, :currency)
    end
end
