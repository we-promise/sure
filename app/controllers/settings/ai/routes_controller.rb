# What each feature uses: its ordered list of models. A save replaces the feature's whole list
# from the submitted order, so positions have no gaps and moving an entry needs no JavaScript.
class Settings::Ai::RoutesController < Settings::Ai::BaseController
  instance_wide read_only: %i[index]

  before_action :set_feature, only: %i[update copy_chat]

  def index
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_routes"), nil ])
    @routes = AiRoute.includes(ai_model: :ai_endpoint).order(:position).group_by(&:feature)
    @models = AiModel.includes(:ai_endpoint).order(:name).to_a
    @paused = paused_models
  end

  def update
    replace_list(entries_params)
    redirect_to settings_ai_routes_path(anchor: @feature), notice: t(".saved", feature: feature_name)
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    redirect_to settings_ai_routes_path(anchor: @feature), alert: error_message(e)
  end

  # Chat's models that can do this feature, in chat's order. Chat's per-entry settings belong to
  # chat, and an agent serves chat only, so neither is copied.
  def copy_chat
    chat = AiRoute.includes(ai_model: :ai_endpoint).where(feature: "chat").order(:position).to_a
    copied, skipped = chat.partition { |route| !route.ai_model.ai_endpoint.agent? && route.ai_model.serves?(@feature) }
    replace_list(copied.map { { ai_model_id: _1.ai_model_id } })
    notice = t(".copied", feature: feature_name, count: copied.size)
    notice += " #{t(".skipped", models: skipped.map { _1.ai_model.name }.to_sentence)}" if skipped.any?
    redirect_to settings_ai_routes_path(anchor: @feature), notice:
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    redirect_to settings_ai_routes_path(anchor: @feature), alert: error_message(e)
  end

  private
    def set_feature
      @feature = params[:feature].to_s
      listed = action_name == "copy_chat" ? Ai::Routes::PAGE_FEATURES : Ai::Routes::PAGE_FEATURES + Ai::Routes::SHADOW_FEATURES
      head :not_found unless listed.map(&:to_s).include?(@feature)
    end

    # The list for this feature and the features saved with it (Ai::Routes.saved_with), whose
    # prompts are their own: a model they keep keeps its prompt (one a config file set).
    def replace_list(entries)
      Ai::ConfigEdit.call do
        [ @feature, *Ai::Routes.saved_with(@feature).map(&:to_s) ].each do |feature|
          prompts = AiRoute.where(feature:).where.not(prompt: nil).pluck(:ai_model_id, :prompt).to_h unless feature == @feature
          AiRoute.where(feature:).delete_all
          entries.each_with_index do |entry, position|
            attributes = feature == @feature ? entry : { **entry.except(:prompt), prompt: prompts[entry[:ai_model_id]] }.compact
            AiRoute.new(feature:, position:, **attributes).save!(context: :page)
          end
        end
      end
    end

    # The page sends the list indexed ("0", "1", ...), in order.
    def entries_params
      entries = params.permit(entries: Settings::Ai::RoutesHelper::ENTRY_FIELDS.map(&:to_sym))[:entries]
      entries = entries.to_h.sort_by { |index, _| index.to_i }.map(&:last) unless entries.nil? || entries.is_a?(Array)
      Array(entries).map { |entry| entry.to_h.symbolize_keys.transform_values(&:presence).compact }
    end

    # "endpoint/model" for each listed model a spending limit has stopped.
    def paused_models
      routes = ai_config.routes.values.flatten
      spend = Ai::Spend.new(endpoints: routes.map(&:endpoint))
      routes.select { spend.stopping(_1) }.map { "#{_1.endpoint.name}/#{_1.model.name}" }.to_set
    end

    def feature_name = helpers.route_title(@feature)
end
