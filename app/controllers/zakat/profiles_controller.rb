class Zakat::ProfilesController < ApplicationController
  include ZakatLocale

  before_action :set_profile

  def edit
  end

  def update
    if @profile.update(profile_params)
      redirect_to zakat_path, notice: t(".updated")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  private
    def set_profile
      @profile = Current.user.zakat_profile || Current.user.build_zakat_profile
    end

    def profile_params
      params.require(:zakat_profile).permit(
        :madhab, :nisab_standard, :calendar, :hawl_anchor_date, :long_debt_policy,
        :stocks_method, :stocks_zakatable_pct, :include_retirement
      )
    end
end
