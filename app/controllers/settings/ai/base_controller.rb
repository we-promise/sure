# The AI settings pages. Family pages need a family admin; instance-wide pages (`instance_wide`)
# need whoever manages instance settings, and are read-only unless the AI configuration's source is
# the UI: under the AI config file or the deprecated ENV every write is refused with 403.
class Settings::Ai::BaseController < ApplicationController
  layout "settings"

  before_action :require_admin!

  rescue_from Ai::ConfigEdit::NotEditable, with: :refuse_write

  # Instance-wide pages: managers only, and writes only under the `ui` source.
  def self.instance_wide(read_only: %i[index show])
    before_action :require_instance_settings_manager
    before_action :require_editable, except: read_only
  end

  private
    def require_instance_settings_manager
      return if Current.user.manages_instance_settings?

      redirect_to settings_ai_features_path, alert: t("settings.ai.not_authorized")
    end

    def require_editable
      refuse_write unless Ai::ConfigEdit.editable?
    end

    # The pages show no forms then, so only a stale page or a crafted request gets here.
    def refuse_write
      render plain: t("settings.ai.read_only.#{Ai::Config.current.source}"), status: :forbidden
    end

    def ai_config = Ai::Config.current

    def error_message(error)
      error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence : error.message
    end

    def ai_breadcrumbs(*trail) = [ [ t("breadcrumbs.home"), root_path ], *trail ]
end
