# Zakat al-Fitr settings: region and currency, verified Islamweb references,
# and the user's own rates. A user's rate is never verified by Islamweb; the
# pages say so wherever it appears.
class Fitr::RatesController < Fitr::BaseController
  before_action :set_rate, only: %i[edit update destroy]

  def index
    @setting = fitr_setting
    @references = @setting.region ? Fitr::References.default.for_region(@setting.region) : []
    @rates = Current.user.fitr_rates.order(hijri_year: :desc, region: :asc, created_at: :asc)
  end

  def new
    @rate = Current.user.fitr_rates.new(
      region: fitr_setting.region,
      hijri_year: Fitr::SeasonYear.new.upcoming,
      unit: Fitr::Units::ALL.first,
      currency: fitr_setting.currency
    )
  end

  def create
    @rate = Current.user.fitr_rates.new(rate_params)

    if @rate.save
      redirect_to fitr_rates_path, notice: t(".created")
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    if @rate.update(rate_params)
      redirect_to fitr_rates_path, notice: t(".updated")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @rate.destroy!
    redirect_to fitr_rates_path, notice: t(".deleted")
  end

  private
    def set_rate
      @rate = Current.user.fitr_rates.find(params[:id])
    end

    # The unit and currency selects keep a value even when their amount is
    # left empty; without an amount they mean nothing.
    def rate_params
      permitted = params.require(:fitr_rate).permit(:region, :hijri_year, :food_type, :quantity_per_person, :unit,
                                                    :cash_per_person, :currency, :source_url, :reference_on, :notes)
      permitted[:unit] = nil if permitted[:quantity_per_person].blank?
      permitted[:currency] = nil if permitted[:cash_per_person].blank?
      permitted
    end

    def fitr_breadcrumbs = [ [ t("fitr.nav.settings"), fitr_rates_path ] ]
end
