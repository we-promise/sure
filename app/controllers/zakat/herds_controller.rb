class Zakat::HerdsController < Zakat::BaseController
  def create
    herd = ZakatLivestockHerd.where(user: Current.user).new(herd_params)
    herd.currency = Current.family.primary_currency_code if herd.currency.blank? && herd.price_per_head

    if herd.save
      redirect_back_to_zakat(notice: t(".saved"))
    else
      redirect_back_to_zakat(alert: herd.errors.full_messages.to_sentence)
    end
  end

  def destroy
    ZakatLivestockHerd.where(user: Current.user).find(params[:id]).destroy
    redirect_back_to_zakat(notice: t(".deleted"))
  end

  private
    def herd_params
      params.require(:zakat_livestock_herd).permit(
        :species, :head_count, :purpose, :held_since, :price_per_head, :currency, :ownership_percent, :note
      ).to_h.transform_values(&:presence).compact
    end
end
