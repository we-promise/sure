# Manual gold/silver prices (for example a local jeweller's rate). A family's
# price for a date overrides the provider's for that family only. Also the
# "Refresh prices" button, which asks for a live refresh in the background.
class Zakat::MetalPricesController < Zakat::BaseController
  def index
    @prices = ZakatMetalPrice.visible_to(Current.family).order(date: :desc).limit(60)
    respond_to do |format|
      format.html { redirect_to zakat_settings_path }
      format.json { render json: @prices.as_json(only: %i[id metal date price_per_gram currency source family_id original_price original_unit purity provider_observed_at fetched_at]) }
    end
  end

  def create
    price = ZakatMetalPrice.where(family: Current.family).find_or_initialize_by(
      metal: price_params[:metal], currency: Current.family.primary_currency_code, date: price_params[:date].presence || Date.current
    )
    price.assign_attributes(
      price_per_gram: per_gram, source: ZakatMetalPrice::MANUAL_SOURCE,
      original_price: entered_price, original_unit: unit, purity: purity, fetched_at: Time.current
    )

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

  # Queues a live refresh unless prices are already fresh or one was asked
  # for in the last minute. The page never waits on the provider.
  def refresh
    queued = ZakatMetalPricesSyncJob.request_live_refresh
    redirect_back_to_zakat(notice: t(queued ? ".queued" : ".fresh"))
  end

  private
    def price_params
      params.require(:zakat_metal_price).permit(:metal, :date, :price, :unit, :karat)
    end

    def entered_price
      price = BigDecimal(price_params[:price].to_s, exception: false)
      price&.positive? ? price : nil
    end

    def unit
      price_params[:unit] == "ounce" ? "troy_ounce" : "gram"
    end

    # 21k gold is 21/24 pure; silver and unspecified karat count as pure.
    def purity
      karat = price_params[:karat].to_i
      price_params[:metal] == "gold" && karat.between?(1, 23) ? (BigDecimal(karat) / 24).round(4) : BigDecimal("1")
    end

    # Accepts a price per gram or per troy ounce, for pure metal or a karat,
    # and stores the price of one pure gram.
    def per_gram
      price = entered_price
      return nil unless price

      price /= Zakat::Profile::TROY_OUNCE_GRAMS if unit == "troy_ounce"
      karat = price_params[:karat].to_i
      price = price * 24 / karat if price_params[:metal] == "gold" && karat.between?(1, 23)
      price.round(6)
    end
end
