# The user's region and currency for Zakat al-Fitr. The region stays empty
# until the user saves one; the family's country is only a suggestion.
class Fitr::SettingsController < Fitr::BaseController
  def edit
    @setting = fitr_setting
    @suggestion = Fitr::SettingSuggestion.new(Current.family)
  end

  def update
    @setting = FitrSetting.create_or_find_by!(user: Current.user)

    if @setting.update(setting_params)
      redirect_to fitr_rates_path, notice: t(".saved")
    else
      @suggestion = Fitr::SettingSuggestion.new(Current.family)
      render :edit, status: :unprocessable_entity
    end
  end

  private
    def setting_params
      params.require(:fitr_setting).permit(:region, :currency)
    end

    def fitr_breadcrumbs = [ [ t("fitr.nav.settings"), fitr_rates_path ] ]
end
