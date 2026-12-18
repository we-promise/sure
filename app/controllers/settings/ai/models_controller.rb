# The models on an endpoint: what each can do (facts about the model, which decide the features
# it may serve), its budgets and its prices.
class Settings::Ai::ModelsController < Settings::Ai::BaseController
  instance_wide read_only: []

  before_action :set_endpoint
  before_action :set_model, only: %i[edit update destroy]

  def new
    @model = @endpoint.ai_models.new(name: params[:name])
    set_form_breadcrumbs
  end

  def create
    @model = @endpoint.ai_models.new(model_params)
    Ai::ConfigEdit.call { @model.save! }
    redirect_to settings_ai_endpoint_path(@endpoint), notice: t(".created", name: @model.name)
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    render_form(:new, e)
  end

  def edit = set_form_breadcrumbs

  def update
    @model.assign_attributes(model_params)
    Ai::ConfigEdit.call { @model.save! }
    redirect_to settings_ai_endpoint_path(@endpoint), notice: t(".updated", name: @model.name)
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    render_form(:edit, e)
  end

  def destroy
    Ai::ConfigEdit.call do
      Ai::FamilyData.removing(models: AiModel.where(id: @model), source: "Settings::Ai::ModelsController") { @model.destroy! }
    end
    redirect_to settings_ai_endpoint_path(@endpoint), notice: t(".deleted", name: @model.name)
  end

  private
    def set_endpoint
      @endpoint = AiEndpoint.find(params[:endpoint_id])
    end

    def set_model
      @model = @endpoint.ai_models.find(params[:id])
    end

    def set_form_breadcrumbs
      @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_endpoints"), settings_ai_endpoints_path ],
                                    [ @endpoint.name, settings_ai_endpoint_path(@endpoint) ],
                                    [ @model.new_record? ? t("settings.ai.models.new.title") : @model.name_was, nil ])
    end

    def render_form(template, error)
      set_form_breadcrumbs
      flash.now[:alert] = error_message(error)
      render template, status: :unprocessable_entity
    end

    def model_params
      permitted = params.require(:ai_model).permit(:name, :context_window, :max_output_tokens, :batch_size, :embedding_dimensions,
                                                   :ocr_prompt, *AiModel::PRICES.values, capabilities: [])
      permitted[:capabilities] = Array(permitted[:capabilities]).compact_blank
      %i[context_window max_output_tokens embedding_dimensions ocr_prompt].push(*AiModel::PRICES.values).each do |field|
        permitted[field] = permitted[field].presence if permitted.key?(field)
      end
      permitted
    end
end
