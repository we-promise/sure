# The models on a provider. Adding one starts from the provider's own list (Ai::ModelList): a model
# Sure knows is added as it is, any other opens the form, which asks what it can do.
class Settings::Ai::ModelsController < Settings::Ai::BaseController
  instance_wide read_only: []

  before_action :set_endpoint
  before_action :set_model, only: %i[edit update destroy]

  # The picker, then the form for the model named.
  def new
    set_breadcrumbs(t(".title"))
    name = params[:name].to_s.strip
    return render :picker if name.blank?

    attributes, @facts_from = Ai::ModelList.new(@endpoint.to_config).described_start(name)
    @model = @endpoint.ai_models.new(AiModel.attributes_from(attributes))
  end

  # The picker's list, in a lazy frame, because the provider can take seconds to answer. Listing
  # runs no model.
  def available
    back = { return_to: params[:return_to] }.compact
    render partial: "settings/ai/models/available", locals: {
      endpoint: @endpoint, list: Ai::ModelList.new(@endpoint.to_config), added: @endpoint.ai_models.pluck(:name),
      add_url: settings_ai_endpoint_models_path(@endpoint), add_params: ->(name) { { ai_model: { name: }, known: "1", **back } },
      form_url: ->(name) { new_settings_ai_endpoint_model_path(@endpoint, name:, **back) }
    }
  end

  def create
    name = params.dig(:ai_model, :name).to_s.strip
    # "Add" on a model Sure knows sends only its name.
    @model = @endpoint.ai_models.new(params[:known] ? starting_attributes(name) : model_params)
    Ai::ConfigEdit.call { @endpoint.agent? ? choose_agent_model! : @model.save! }
    Ai::ProbeJob.perform_later_for_endpoint(@endpoint.name)
    frame_redirect_to after_adding, notice: t(".created", name: @model.name)
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    render_form(:new, e)
  end

  def edit = set_breadcrumbs(@model.name)

  def update
    @model.assign_attributes(model_params)
    Ai::ConfigEdit.call { @model.save! }
    Ai::ProbeJob.perform_later_for_endpoint(@endpoint.name)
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

    def set_breadcrumbs(title)
      @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_server"), settings_ai_server_path ],
                                    [ @endpoint.name, settings_ai_endpoint_path(@endpoint) ], [ title, nil ])
    end

    def starting_attributes(name) = AiModel.attributes_from(Ai::ModelList.new(@endpoint.to_config).starting_point(name))

    # An agent answers with one model, under the name it lists itself as: choosing another renames
    # it, which keeps its place in chat's agents.
    def choose_agent_model!
      if (current = @endpoint.ai_models.order(:created_at).first)
        current.update!(name: @model.name)
        @model = current
      else
        @model.save!
        AiRoute.replace_chat_list!(AiRoute.in_order("chat").select(&:agent?).map(&:entry) + [ { ai_model_id: @model.id } ], agents: true)
      end
    end

    # A model for documents goes back to Documents, which was waiting for one. Any other shows on its
    # provider's page, which offers it for chat when chat has none.
    def after_adding
      return documents_path_choosing(@endpoint, @model) if for_documents? && @model.capable?(:embedding)

      settings_ai_endpoint_path(@endpoint, return_to: params[:return_to])
    end

    def render_form(template, error)
      set_breadcrumbs(@model.new_record? ? t("settings.ai.models.new.title") : @model.name_was)
      flash.now[:alert] = error_message(error)
      render template, status: :unprocessable_entity
    end

    def model_params
      permitted = params.require(:ai_model).permit(:name, :context_window, :max_output_tokens, :batch_size, :embedding_dimensions,
                                                   :ocr_prompt, *AiModel::PRICES.values, capabilities: [])
      permitted[:capabilities] = Array(permitted[:capabilities]).compact_blank
      permitted[:ocr_prompt] = permitted[:ocr_prompt].presence if permitted.key?(:ocr_prompt)
      permitted
    end
end
