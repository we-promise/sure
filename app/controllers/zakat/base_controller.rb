class Zakat::BaseController < ApplicationController
  before_action :require_preview_features!

  private
    def redirect_back_to_zakat(notice: nil, alert: nil)
      respond_to do |format|
        format.html { redirect_back_or_to zakat_path, notice: notice, alert: alert }
        format.turbo_stream { redirect_back_or_to zakat_path, notice: notice, alert: alert }
        format.json { head(alert ? :unprocessable_entity : :ok) }
      end
    end
end
