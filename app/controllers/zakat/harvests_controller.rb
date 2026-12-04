class Zakat::HarvestsController < Zakat::BaseController
  def create
    harvest = ZakatHarvest.where(user: Current.user).new(harvest_params)
    harvest.currency = Current.family.primary_currency_code if harvest.currency.blank? && (harvest.price_per_kg || harvest.costs_amount)

    if harvest.save
      redirect_back_to_zakat(notice: t(".saved"))
    else
      redirect_back_to_zakat(alert: harvest.errors.full_messages.to_sentence)
    end
  end

  def destroy
    ZakatHarvest.where(user: Current.user).find(params[:id]).destroy
    redirect_back_to_zakat(notice: t(".deleted"))
  end

  private
    def harvest_params
      params.require(:zakat_harvest).permit(
        :crop, :harvested_on, :quantity_kg, :irrigation, :output_kg, :costs_amount, :price_per_kg, :currency, :ownership_percent, :note
      ).to_h.transform_values(&:presence).compact
    end
end
