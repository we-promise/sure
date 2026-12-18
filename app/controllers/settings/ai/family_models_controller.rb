# Models the household adds on an endpoint it holds a key for. They always run on that key.
class Settings::Ai::FamilyModelsController < Settings::Ai::BaseController
  before_action :set_model, only: %i[update destroy]

  def create
    credential = Current.family.ai_endpoint_credentials.find_by!(ai_endpoint_id: params.dig(:ai_family_model, :ai_endpoint_id))
    model = credential.ai_family_models.create!(with_registry_facts(model_params, credential))
    redirect_to settings_ai_keys_path(anchor: "models"), notice: t(".added", name: model.name)
  rescue ActiveRecord::RecordInvalid => e
    redirect_to settings_ai_keys_path(anchor: "models"), alert: error_message(e)
  end

  def update
    @model.update!(model_params)
    redirect_to settings_ai_keys_path(anchor: "models"), notice: t(".updated", name: @model.name)
  rescue ActiveRecord::RecordInvalid => e
    redirect_to settings_ai_keys_path(anchor: "models"), alert: error_message(e)
  end

  def destroy
    ApplicationRecord.transaction do
      @model.destroy!
      AiFamilyRoute.prune_empty!
    end
    redirect_to settings_ai_keys_path(anchor: "models"), notice: t(".removed", name: @model.name)
  end

  private
    def set_model
      @model = Current.family.ai_family_models.find(params[:id])
    end

    # A model the registry lists takes its capabilities and prices from there, unless the admin
    # gave their own.
    def with_registry_facts(attributes, credential)
      suggestion = Ai::ModelRegistry.models_for(credential.endpoint_config).find { _1.name == attributes[:name] } or return attributes

      attributes.merge(capabilities: attributes[:capabilities].presence || suggestion.capabilities,
                       input_cost_per_mtok: attributes[:input_cost_per_mtok] || suggestion.input_price,
                       output_cost_per_mtok: attributes[:output_cost_per_mtok] || suggestion.output_price)
    end

    def model_params
      permitted = params.require(:ai_family_model).permit(:name, :input_cost_per_mtok, :output_cost_per_mtok, capabilities: [])
      permitted[:capabilities] = Array(permitted[:capabilities]).compact_blank if permitted.key?(:capabilities)
      permitted.transform_values { _1.is_a?(String) ? _1.strip.presence : _1 }
    end
end
