# Zakat paid outside tracked accounts, optionally tagged with one of the
# eight recipient categories.
class Zakat::PaymentsController < Zakat::BaseController
  def create
    payment = ZakatPayment.where(user: Current.user).new(payment_params)
    payment.currency = Current.family.primary_currency_code if payment.currency.blank?

    if payment.save
      redirect_back_to_zakat(notice: t(".saved"))
    else
      redirect_back_to_zakat(alert: payment.errors.full_messages.to_sentence)
    end
  end

  def destroy
    ZakatPayment.where(user: Current.user).find(params[:id]).destroy
    redirect_back_to_zakat(notice: t(".deleted"))
  end

  private
    def payment_params
      params.require(:zakat_payment).permit(:paid_on, :amount, :currency, :recipient_category, :note)
    end
end
