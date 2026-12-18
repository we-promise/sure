# How far the household trusts a calibrated answer, and how often a second model sees its data for
# comparison. Behind the preview gate, as the categorization settings have been.
class Settings::Ai::CategorizationsController < Settings::Ai::BaseController
  before_action :require_preview

  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_categorization"), nil ])
    @calibrated = Current.family.ai_routes_for(:categorize).any? { _1.model.capable?(:calibrated_confidence) }
  end

  def update
    permitted = params.require(:family).permit(:categorization_confidence_threshold, :categorization_shadow_rate)
    updates = permitted.to_h.compact_blank.transform_values { unit_interval(_1) }
    return redirect_to(settings_ai_categorization_path, alert: t(".invalid")) if updates.value?(:invalid)

    Current.family.update!(updates)
    redirect_to settings_ai_categorization_path, notice: t(".saved")
  end

  private
    def require_preview
      redirect_to settings_ai_features_path unless preview_features_enabled?
    end

    def unit_interval(raw)
      value = Float(raw.to_s.strip)
      value.between?(0, 1) ? value : :invalid
    rescue ArgumentError
      :invalid
    end
end
