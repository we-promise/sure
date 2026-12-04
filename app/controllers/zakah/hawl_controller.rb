class Zakah::HawlController < ApplicationController
  include ZakahFeatureGuardable

  def edit
    @setting = zakah_setting
  end

  # Saves only the user's own hawl start date and when they confirmed it.
  def update
    @setting = zakah_setting!

    if @setting.confirm_hawl_start(hawl_params[:hawl_start_on])
      redirect_to zakah_path, notice: t(".saved")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  private
    def hawl_params
      params.require(:zakah_setting).permit(:hawl_start_on)
    end
end
