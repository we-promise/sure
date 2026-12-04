class Zakat::PaymentsController < ApplicationController
  include ZakatLocale

  def index
    @payments = Current.user.zakat_payments.includes(:entry).order(paid_on: :desc)
    @payment = Current.user.zakat_payments.new(paid_on: Date.current, currency: Current.family.currency, kind: "payment")
  end

  def create
    @payment = Current.user.zakat_payments.new(payment_params)
    @payment.currency = Current.family.currency if @payment.currency.blank?

    if @payment.save
      redirect_to zakat_payments_path, notice: t(".created")
    else
      redirect_to zakat_payments_path, alert: t(".error", error: @payment.errors.full_messages.to_sentence)
    end
  end

  def destroy
    Current.user.zakat_payments.find(params[:id]).destroy!
    redirect_to zakat_payments_path, notice: t(".deleted")
  end

  private
    def payment_params
      params.require(:zakat_payment).permit(:amount, :currency, :paid_on, :hawl_end_date, :kind, :note, :entry_id)
    end
end
