# The AI settings pages. Family pages need a family admin; instance-wide pages (`instance_wide`)
# need whoever manages instance settings, and are read-only unless the AI configuration's source is
# the UI: under the AI config file or the deprecated ENV every write is refused with 403.
class Settings::Ai::BaseController < ApplicationController
  # What a key field shows for a stored key; submitting it unchanged keeps the key.
  MASKED_KEY = "********".freeze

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

    def require_super_admin
      redirect_to settings_ai_features_path, alert: t("settings.ai.not_authorized") unless Current.user.super_admin?
    end

    # The most a decimal(10, 2) limit column holds.
    MAX_COST_CAP = BigDecimal("99999999.99")

    # A money field: blank is no limit; anything else must be from zero to what the column holds.
    def cost_cap(value)
      return nil if value.blank?

      amount = BigDecimal(value.to_s, exception: false)
      amount if amount&.finite? && amount.between?(0, MAX_COST_CAP)
    end

    def error_message(error)
      error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence : error.message
    end

    def ai_breadcrumbs(*trail) = [ [ t("breadcrumbs.home"), root_path ], *trail ]

    # A field holding a share from 0 to 1: nil when blank, the number, or :invalid.
    def share_param(raw)
      return if raw.blank?

      value = Float(raw.to_s.strip)
      value.between?(0, 1) ? value : :invalid
    rescue ArgumentError
      :invalid
    end
end
