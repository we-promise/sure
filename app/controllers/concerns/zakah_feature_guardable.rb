# Guards every Zakah surface: preview features first (its flash points at
# Settings → Preferences), then the user's own Zakah toggle.
module ZakahFeatureGuardable
  extend ActiveSupport::Concern

  included do
    before_action :require_preview_features!
    before_action :require_zakah_enabled!
  end

  private
    # Lands where require_preview_features! does: the dashboard, with a flash
    # pointing at the toggle in Settings → Preferences.
    def require_zakah_enabled!
      return if Current.user.zakah_enabled?

      redirect_to root_path, alert: t("zakah.not_enabled")
    end

    # Reads never create a row; the default madhab comes from the column default.
    def zakah_setting = Current.user.zakah_setting || Current.user.build_zakah_setting

    # Writes; race-safe with the unique index on user_id.
    def zakah_setting! = ZakahSetting.create_or_find_by!(user: Current.user)
end
