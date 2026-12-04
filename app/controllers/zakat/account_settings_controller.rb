# Per-account zakat treatment, zakatable percentage, ownership share and the
# amount of a loan due in the next 12 months. Only accounts that count in the
# user's finances can be configured.
class Zakat::AccountSettingsController < Zakat::BaseController
  def update
    account = BalanceSheet::HistoricalAccountScope.new(Current.family, user: Current.user).relation.find(params[:account_id])
    setting = ZakatAccountSetting.where(user: Current.user).find_or_initialize_by(account: account)
    setting.assign_attributes(setting_params)

    if setting_params.values.all?(&:blank?)
      setting.destroy if setting.persisted?
      redirect_back_to_zakat(notice: t(".reset"))
    elsif setting.save
      redirect_back_to_zakat(notice: t(".saved"))
    else
      redirect_back_to_zakat(alert: setting.errors.full_messages.to_sentence)
    end
  end

  private
    def setting_params
      @setting_params ||= params.require(:zakat_account_setting)
        .permit(:treatment, :zakatable_percent, :ownership_percent, :annual_due_amount)
        .to_h
        .transform_values(&:presence)
    end
end
