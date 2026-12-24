# Models the household adds on a provider it holds a key for, picked from the provider's own list, read
# with the household's key. They always run on that key.
class Settings::Ai::FamilyModelsController < Settings::Ai::BaseController
  before_action :set_credential, only: %i[new available create]
  before_action :set_model, only: %i[edit update destroy]

  # The picker, then the form for the model named.
  def new
    set_breadcrumbs(t(".title"))
    name = params[:name].to_s.strip
    return render :picker if name.blank?

    @model = @credential.ai_family_models.new(name:, capabilities: known_facts(name).fetch(:capabilities, []))
  end

  def available
    endpoint = @credential.endpoint_config
    render partial: "settings/ai/models/available", locals: {
      endpoint:, list: Ai::ModelList.new(endpoint), added: @credential.ai_family_models.pluck(:name), add_url: settings_ai_family_models_path,
      add_params: ->(name) { { ai_family_model: { name:, ai_endpoint_id: @credential.ai_endpoint_id } } },
      form_url: ->(name) { new_settings_ai_family_model_path(endpoint_id: @credential.ai_endpoint_id, name:) }
    }
  end

  # What the admin leaves blank comes from what Sure knows of the model.
  def create
    @model = @credential.ai_family_models.new(model_params)
    @model.assign_attributes(known_facts(@model.name).select { |field, _| @model.public_send(field).blank? })
    @model.save!
    # A key saved before the provider had any model had nothing to be checked with.
    if @credential.failure
      @credential.update!(check_result: "checking")
      Ai::KeyProbeJob.perform_later(@credential.id)
    end
    redirect_to settings_ai_features_path(anchor: "models"), notice: t(".added", name: @model.name)
  rescue ActiveRecord::RecordInvalid => e
    render_form(:new, e)
  end

  def edit = set_breadcrumbs(@model.name)

  # A price left blank goes back to the published one.
  def update
    @model.update!(model_params)
    redirect_to settings_ai_features_path(anchor: "models"), notice: t(".updated", name: @model.name)
  rescue ActiveRecord::RecordInvalid => e
    render_form(:edit, e)
  end

  def destroy
    ApplicationRecord.transaction do
      @model.destroy!
      AiFamilyRoute.turn_off_empty!
    end
    redirect_to settings_ai_features_path(anchor: "models"), notice: t(".removed", name: @model.name)
  end

  private
    def set_credential
      endpoint_id = params[:endpoint_id] || params.dig(:ai_family_model, :ai_endpoint_id)
      @credential = Current.family.ai_endpoint_credentials.usable.find_by!(ai_endpoint_id: endpoint_id)
    end

    def set_model
      @model = Current.family.ai_family_models.find(params[:id])
      @credential = @model.ai_endpoint_credential
    end

    def render_form(template, error)
      set_breadcrumbs(@model.new_record? ? t("settings.ai.family_models.new.title") : @model.name_was)
      flash.now[:alert] = error_message(error)
      render template, status: :unprocessable_entity
    end

    def set_breadcrumbs(title)
      @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), settings_ai_features_path ], [ @credential.ai_endpoint.name, settings_ai_features_path(anchor: "keys") ],
                                    [ title, nil ])
    end

    def known_facts(name)
      endpoint = @credential.endpoint_config
      listed = Ai::ModelRegistry.models_for(endpoint).find { _1.name == name }
      { capabilities: Ai::ModelList.new(endpoint).starting_point(name)["capabilities"], input_cost_per_mtok: listed&.input_price,
        output_cost_per_mtok: listed&.output_price }.compact
    end

    def model_params
      permitted = params.require(:ai_family_model).permit(:name, :input_cost_per_mtok, :output_cost_per_mtok, capabilities: [])
      permitted[:capabilities] = Array(permitted[:capabilities]).compact_blank if permitted.key?(:capabilities)
      permitted.transform_values { _1.is_a?(String) ? _1.strip.presence : _1 }
    end
end
