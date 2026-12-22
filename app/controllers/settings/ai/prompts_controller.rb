# One feature's prompt: which version the household uses, and its own words. The question "Dig in with
# AI" asks is on chat's page. For a family admin.
class Settings::Ai::PromptsController < Settings::Ai::BaseController
  KEYS = { "chat" => %i[chat_system insight_dig_in], "categorize" => %i[categorize_transactions], "detect_merchants" => %i[detect_merchants] }.freeze

  before_action :set_keys

  # `version` shows another version's text before it's saved.
  def show
    title = t(".title", feature: helpers.feature_name(@feature))
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), settings_ai_features_path(anchor: @feature) ], [ title, nil ])
    @chosen = @keys.index_with { |key| Current.family.ai_prompt_versions(key).find { _1 == params[:version] && params[:key] == key.to_s } || Current.family.ai_prompt_version(key) }
    @dropped = Current.family.dropped_ai_prompt_overrides.select { @keys.include?(_1[:key].to_sym) }
  end

  def update
    key = @keys.find { _1.to_s == params[:key] }
    version = Current.family.ai_prompt_versions(key).find { _1 == params[:version] } if key
    return redirect_to(settings_ai_prompt_path(@feature), alert: t(".invalid")) unless version

    Current.family.choose_ai_prompt!(key, version:, words: params[:words].to_s)
    Current.family.clear_dropped_ai_prompt_override(key)
    redirect_to settings_ai_prompt_path(@feature), notice: t(".saved")
  rescue ActiveRecord::RecordInvalid => e
    # Shown again rather than redirected, so what was typed isn't lost.
    @words = params[:words]
    Current.family.restore_attributes
    flash.now[:alert] = e.record.errors.full_messages.first
    show
    render :show, status: :unprocessable_entity
  end

  private
    def set_keys
      @feature = params[:feature]
      @keys = KEYS[@feature] or redirect_to(settings_ai_features_path)
    end
end
