# The household's own list of models per feature, in place of the instance route. A save replaces
# the feature's whole list (and the lists saved with it, Ai::Routes.saved_with) in one transaction.
# Each entry is a token: "model:<ai_models id>" for an operator model, "own:<ai_family_models id>"
# for the household's.
class Settings::Ai::FamilyRoutesController < Settings::Ai::BaseController
  before_action :set_feature, except: :index

  def index
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_family_routes"), nil ])
    @routes = Current.family.ai_family_routes.includes(entries: [ { ai_model: :ai_endpoint }, { ai_family_model: { ai_endpoint_credential: :ai_endpoint } } ])
                     .index_by(&:feature)
    @instance_models = AiRoute.includes(ai_model: :ai_endpoint).order(:position).group_by(&:feature)
                              .transform_values { |routes| routes.map(&:ai_model).reject { _1.ai_endpoint.agent? } }
    @models = AiModel.joins(:ai_endpoint).where(ai_endpoints: { agent: false }).includes(:ai_endpoint).order(:name).to_a
    @own_models = Current.family.ai_family_models.includes(ai_endpoint_credential: :ai_endpoint).order(:name).to_a
    @keyed_endpoints = Current.family.ai_endpoint_credentials.pluck(:ai_endpoint_id).to_set
  end

  def update
    replace_list(models_from(Array(params[:entries]).compact_blank))
    redirect_to settings_ai_family_routes_path(anchor: @feature), notice: t(".saved", feature: feature_name)
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    redirect_to settings_ai_family_routes_path(anchor: @feature), alert: error_message(e)
  end

  # Starts the household's list from the instance route's models, without agents.
  def customise
    instance = AiRoute.includes(ai_model: :ai_endpoint).where(feature: @feature).order(:position).map(&:ai_model)
    replace_list(instance.reject { _1.ai_endpoint.agent? })
    redirect_to settings_ai_family_routes_path(anchor: @feature), notice: t(".customised", feature: feature_name)
  rescue ActiveRecord::RecordInvalid => e
    redirect_to settings_ai_family_routes_path(anchor: @feature), alert: error_message(e)
  end

  # The models in the household's chat route (its own or the instance's) that can do this feature.
  def copy_chat
    chat = Current.family.ai_family_routes.find_by(feature: "chat")
    models = chat ? chat.entries.map(&:model) : AiRoute.where(feature: "chat").order(:position).map(&:ai_model)
    copied, skipped = models.partition { |model| !(model.is_a?(AiModel) && model.ai_endpoint.agent?) && model.serves?(@feature) }
    replace_list(copied)
    notice = t(".copied", feature: feature_name, count: copied.size)
    notice += " #{t(".skipped", models: skipped.map(&:name).to_sentence)}" if skipped.any?
    redirect_to settings_ai_family_routes_path(anchor: @feature), notice:
  rescue ActiveRecord::RecordInvalid => e
    redirect_to settings_ai_family_routes_path(anchor: @feature), alert: error_message(e)
  end

  def turn_off
    replace_list([], off: true)
    redirect_to settings_ai_family_routes_path(anchor: @feature), notice: t(".turned_off", feature: feature_name)
  end

  # Back to the instance route.
  def destroy
    Current.family.ai_family_routes.where(feature: features).destroy_all
    redirect_to settings_ai_family_routes_path(anchor: @feature), notice: t(".reset", feature: feature_name)
  end

  private
    def set_feature
      @feature = params[:feature].to_s
      head :not_found unless Ai::Routes::PAGE_FEATURES.map(&:to_s).include?(@feature)
    end

    def features = [ @feature, *Ai::Routes.saved_with(@feature).map(&:to_s) ]

    # An empty list that isn't Off is no list: the feature goes back to the instance route.
    def replace_list(models, off: false)
      ApplicationRecord.transaction do
        features.each do |feature|
          Current.family.ai_family_routes.where(feature:).destroy_all
          next if models.empty? && !off

          route = Current.family.ai_family_routes.create!(feature:, off:)
          models.each_with_index do |model, position|
            route.entries.create!(position:, ai_model: (model if model.is_a?(AiModel)), ai_family_model: (model if model.is_a?(AiFamilyModel)))
          end
        end
      end
    end

    # Only the household's own models and the instance's models can be listed.
    def models_from(tokens)
      tokens.map do |token|
        kind, id = token.to_s.split(":", 2)
        case kind
        when "model" then AiModel.find(id)
        when "own" then Current.family.ai_family_models.find(id)
        else raise ActiveRecord::RecordNotFound, "unknown entry #{token.inspect}"
        end
      end
    end

    def feature_name = t("ai.consent_rows.#{Ai::Routes.row_key(@feature)}")
end
