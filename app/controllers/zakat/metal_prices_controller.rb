# Manual gold/silver prices (for example a local jeweller's rate). A family's
# price for a date overrides the provider's for that family only.
class Zakat::MetalPricesController < Zakat::BaseController
  def index
    @prices = ZakatMetalPrice.visible_to(Current.family).order(date: :desc).limit(60)
    respond_to do |format|
      format.html { redirect_to zakat_settings_path }
      format.json { render json: @prices.as_json(only: %i[id metal date price_per_gram currency source family_id]) }
    end
  end

  def create
    price = ZakatMetalPrice.where(family: Current.family).find_or_initialize_by(
      metal: price_params[:metal], currency: Current.family.primary_currency_code, date: price_params[:date].presence || Date.current
    )
    price.assign_attributes(price_per_gram: per_gram, source: ZakatMetalPrice::MANUAL_SOURCE)

    if price.save
      redirect_back_to_zakat(notice: t(".saved"))
    else
      redirect_back_to_zakat(alert: price.errors.full_messages.to_sentence)
    end
  end

  def destroy
    ZakatMetalPrice.where(family: Current.family).find(params[:id]).destroy
    redirect_back_to_zakat(notice: t(".deleted"))
  end

  private
    def price_params
      params.require(:zakat_metal_price).permit(:metal, :date, :price, :unit, :karat)
    end

    # Accepts a price per gram or per troy ounce, for pure metal or a karat
    # (21k gold is 21/24 pure), and stores the price of one pure gram.
    def per_gram
      price = BigDecimal(price_params[:price].to_s, exception: false)
      return nil unless price&.positive?

      price /= Zakat::Profile::TROY_OUNCE_GRAMS if price_params[:unit] == "ounce"
      karat = price_params[:karat].to_i
      price = price * 24 / karat if price_params[:metal] == "gold" && karat.between?(1, 23)
      price.round(6)
    end
end
