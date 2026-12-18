# The models each feature uses: chat's models or an ordered list of its own, and how much each one
# thinks. A list is saved whole, from the submitted order, so positions have no gaps and moving an
# entry needs no JavaScript.
class Settings::Ai::RoutesController < Settings::Ai::BaseController
  instance_wide read_only: []

  before_action :set_feature

  rescue_from ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid do |error|
    @focus = nil
    respond(alert: error_message(error))
  end

  def update
    Ai::ConfigEdit.call do
      if @feature == "chat"
        AiRoute.replace_chat_list!(entries_params, agents: params[:agents] == "1")
      else
        AiRoute.replace_list!(@feature, entries_params)
      end
    end
    @focus = params[:focus]
    respond
  end

  # "Use chat's models", on or off.
  def follow_chat
    return head :not_found if @feature == "chat"

    Ai::ConfigEdit.call do
      params[:follow_chat] == "1" ? Ai::ChatFollowers.set(@feature, follows: true) : Ai::ChatFollowers.start_own_list!(@feature)
    end
    respond
  end

  # Saved on its own, so a page left open can't bring back a list someone has changed since.
  def thinking
    Ai::ConfigEdit.call do
      AiRoute.where(feature: [ @feature, *Ai::Routes.saved_with(@feature) ].map(&:to_s), ai_model_id: params[:model])
             .find_each { _1.update!(reasoning_effort: params[:reasoning_effort].presence) }
    end
    respond
  end

  private
    def set_feature
      @feature = params[:feature].to_s
      listed = action_name == "follow_chat" ? Ai::Routes::PAGE_FEATURES : Ai::Routes::PAGE_FEATURES + Ai::Routes::SHADOW_FEATURES
      head :not_found unless listed.map(&:to_s).include?(@feature)
    end

    # Replaces the rows in place, so nothing typed elsewhere on the page is lost. Every row follows
    # chat's, so a change to chat's replaces them all.
    def respond(alert: nil)
      respond_to do |format|
        format.html { redirect_to helpers.server_models_path(@feature), alert: }
        format.turbo_stream do
          flash.now[:alert] = alert if alert
          load_household_models
          features = @feature == "chat" ? Ai::Routes::PAGE_FEATURES : [ @feature.to_sym ]
          streams = features.map { helpers.feature_models_stream(_1, focus: @focus) }
          streams += features.map { helpers.feature_about_stream(_1) } if !helpers.household_choices_shown? && Ai::Routes::PAGE_FEATURES.include?(features.first)
          streams << helpers.agents_stream(focus: @focus) if @feature == "chat"
          render turbo_stream: streams + Array(flash_notification_stream_items)
        end
      end
    end

    # The page sends the list indexed ("0", "1", ...), in order.
    def entries_params
      entries = params.permit(entries: Settings::Ai::RoutesHelper::ENTRY_FIELDS.map(&:to_sym))[:entries]
      entries = entries.to_h.sort_by { |index, _| index.to_i }.map(&:last) unless entries.nil? || entries.is_a?(Array)
      Array(entries).map { |entry| entry.to_h.symbolize_keys.transform_values(&:presence).compact }
    end
end
