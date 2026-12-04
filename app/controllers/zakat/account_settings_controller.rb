# A user's own zakat view of an account they can see. Read-only collaborators
# may classify too: this writes only their personal setting, never the account.
class Zakat::AccountSettingsController < ApplicationController
  include ZakatLocale

  before_action :set_setting

  def edit
  end

  def update
    @setting.assign_attributes(setting_params)
    @setting.category = @setting.category.presence

    if @setting.save
      redirect_to zakat_path, notice: t(".updated")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  private
    def set_setting
      @account = Account.accessible_by(Current.user).find(params[:account_id])
      @setting = Current.user.zakat_account_settings.find_or_initialize_by(account: @account)
      @default_category = Zakat::Classifier.default_category(@account, trade_intent: @setting.trade_intent_at_acquisition)
    end

    def setting_params
      params.require(:zakat_account_setting).permit(
        :category, :ownership_pct, :trade_intent_at_acquisition, :metal_weight_grams, :metal_karat,
        :retirement_deduction_pct, :zakatable_pct, :monthly_installment, :receivable_strength,
        :excluded, :exclusion_reason, :owned_by_minor
      )
    end
end
