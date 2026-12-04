class ZakahController < ApplicationController
  before_action :require_preview_features!
  before_action :require_zakah_enabled!

  def show
  end

  private
    # Lands where require_preview_features! does: the dashboard, with a flash
    # pointing at the toggle in Settings → Preferences.
    def require_zakah_enabled!
      return if Current.user.zakah_enabled?

      redirect_to root_path, alert: t("zakah.not_enabled")
    end
end
