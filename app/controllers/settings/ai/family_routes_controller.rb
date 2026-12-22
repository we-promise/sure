# The household's own models per feature, in place of the server's: chat's, or a list. A save replaces
# the feature's whole list. Each entry names its model as "model:<ai_models id>" for one of the
# server's or "own:<ai_family_models id>" for one of the household's.
class Settings::Ai::FamilyRoutesController < Settings::Ai::BaseController
  before_action :set_feature

  rescue_from ActiveRecord::RecordInvalid do |error|
    @focus = nil
    respond(alert: error_message(error))
  end
  rescue_from(ActiveRecord::RecordNotFound) { respond(alert: t("settings.ai.family_routes.model_gone")) }

  def update
    AiFamilyRoute.replace_list!(Current.family, @feature, entries_params)
    @focus = params[:focus]
    respond
  end

  # "Choose our own": starts from the list in use.
  def customise
    AiFamilyRoute.start_list!(Current.family, @feature)
    respond
  end

  # "Use chat's models", on or off.
  def follow_chat
    return head :not_found if @feature == "chat"

    params[:follow_chat] == "1" ? AiFamilyRoute.follow_chat!(Current.family, @feature) : AiFamilyRoute.start_list!(Current.family, @feature)
    respond
  end

  # Saved on its own, so a page left open can't bring back a list someone has changed since.
  def thinking
    model = find_model(params[:model])
    AiFamilyRoute.saved_with(Current.family, @feature).with_models.flat_map(&:entries)
           .select { _1.model == model }.each { _1.update!(reasoning_effort: params[:reasoning_effort].presence) }
    respond
  end

  # Back to the server's models.
  def destroy
    AiFamilyRoute.saved_with(Current.family, @feature).destroy_all
    respond
  end

  private
    def set_feature
      @feature = params[:feature].to_s
      head :not_found unless Ai::Routes::PAGE_FEATURES.map(&:to_s).include?(@feature)
    end

    # Replaces the rows in place, so nothing typed elsewhere on the page is lost.
    def respond(alert: nil)
      respond_to do |format|
        format.html { redirect_to settings_ai_features_path(anchor: @feature), alert: }
        format.turbo_stream do
          flash.now[:alert] = alert if alert
          load_household_models
          features = @feature == "chat" ? Ai::Routes::PAGE_FEATURES : [ @feature.to_sym ]
          render turbo_stream: features.flat_map { [ helpers.feature_about_stream(_1), helpers.household_models_stream(_1, focus: @focus) ] } + Array(flash_notification_stream_items)
        end
      end
    end

    def entries_params
      entries = params.permit(entries: :model)[:entries].to_h
      entries.sort_by { |index, _| index.to_i }.map { |_, entry| { model: find_model(entry[:model]) } }
    end

    # Only the household's own models and the server's can be listed.
    def find_model(token)
      kind, id = token.to_s.split(":", 2)
      case kind
      when "model" then AiModel.find(id)
      when "own" then Current.family.ai_family_models.find(id)
      else raise ActiveRecord::RecordNotFound, "unknown entry #{token.inspect}"
      end
    end
end
