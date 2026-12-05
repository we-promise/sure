# Gold and silver the user owns, entered by weight on the zakat page.
class Zakat::MetalHoldingsController < Zakat::BaseController
  def create
    holding = ZakatMetalHolding.where(user: Current.user).new(holding_params)

    if holding.save
      redirect_back_to_zakat(notice: t(".saved"))
    else
      redirect_back_to_zakat(alert: holding.errors.full_messages.to_sentence)
    end
  end

  def destroy
    ZakatMetalHolding.where(user: Current.user).find(params[:id]).destroy
    redirect_back_to_zakat(notice: t(".deleted"))
  end

  private
    # The form sends a purity option ("k21", "s925"); the stored value is the
    # share of pure metal for that option and metal.
    def holding_params
      permitted = params.require(:zakat_metal_holding).permit(:metal, :grams, :purity_option, :purpose, :acquired_on, :name)
      option = permitted.delete(:purity_option)
      permitted[:purity] = ZakatMetalHolding::PURITIES.dig(permitted[:metal].to_s, option.to_s)
      permitted.to_h.transform_values(&:presence).compact
    end
end
