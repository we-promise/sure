# Where AI can run: each endpoint, its key, its models and its monthly spending limit. A new one
# starts from a preset (config/ai/presets), which fills its models and the routes of features that
# have none.
class Settings::Ai::EndpointsController < Settings::Ai::BaseController
  instance_wide read_only: %i[index show agent_models]


  before_action :set_endpoint, only: %i[show update destroy agent_models]

  def index
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_endpoints"), nil ])
    @endpoints = AiEndpoint.includes(:ai_models).order(:name)
    @spend = Ai::Spend.by_endpoint(@endpoints.map(&:name))
  end

  # The preset picker, then the form filled from the chosen preset (or blank, for "custom").
  def new
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_endpoints"), settings_ai_endpoints_path ], [ t(".title"), nil ])
    return render :presets if params[:preset].blank?

    @endpoint = params[:preset] == "custom" ? AiEndpoint.new(protocol: "compatible") : AiEndpoint.from_preset(params[:preset])
  rescue KeyError
    redirect_to new_settings_ai_endpoint_path, alert: t(".unknown_preset")
  end

  def create
    @endpoint = params[:preset].present? && params[:preset] != "custom" ? AiEndpoint.from_preset(params[:preset]) : AiEndpoint.new
    @endpoint.assign_attributes(endpoint_params)
    routed = Ai::ConfigEdit.call do
      @endpoint.save!(context: :page)
      @endpoint.add_default_routes!
    end
    notice = routed.any? ? t(".created_with_routes", features: feature_names(routed)) : t(".created")
    redirect_to settings_ai_endpoint_path(@endpoint), notice:
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_endpoints"), settings_ai_endpoints_path ], [ t(".title"), nil ])
    flash.now[:alert] = error_message(e)
    render :new, status: :unprocessable_entity
  end

  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_endpoints"), settings_ai_endpoints_path ], [ @endpoint.name, nil ])
    @spent = Ai::Spend.by_endpoint([ @endpoint.name ])[@endpoint.name].to_f
    @routed_features = AiRoute.joins(:ai_model).where(ai_models: { ai_endpoint_id: @endpoint.id }).distinct.pluck(:feature)
  end

  def update
    @endpoint.assign_attributes(endpoint_params)
    Ai::ConfigEdit.call { @endpoint.save!(context: :page) }
    redirect_to settings_ai_endpoint_path(@endpoint), notice: t(".updated")
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    flash.now[:alert] = error_message(e)
    show
    render :show, status: :unprocessable_entity
  end

  def destroy
    Ai::ConfigEdit.call do
      Ai::FamilyData.removing(endpoints: AiEndpoint.where(id: @endpoint), source: "Settings::Ai::EndpointsController") { @endpoint.destroy! }
    end
    redirect_to settings_ai_endpoints_path, notice: t(".deleted", name: @endpoint.name)
  end

  # An agent's /models, read with the stored endpoint's URL and key, never the web's ENV. It lists
  # models; it never calls one.
  def agent_models
    return head :not_found unless @endpoint.agent?

    begin
      @agent_models = Assistant::External::ModelCatalog.new(url: @endpoint.base_url, token: @endpoint.api_key,
                                                            open_timeout: 3, read_timeout: 5).models
    rescue Assistant::External::ModelCatalog::Error, URI::InvalidURIError => e
      @agent_models_error = e.message
    end
    render partial: "settings/ai/endpoints/agent_models", locals: { endpoint: @endpoint }
  end

  private
    def set_endpoint
      @endpoint = AiEndpoint.find(params[:id])
    end

    # A blank or masked key keeps the stored one; "Remove the key" clears it. Extra headers are
    # replaced only when new ones are given, since their values can be credentials.
    def endpoint_params
      permitted = params.require(:ai_endpoint).permit(
        :name, :protocol, :base_url, :api_key, :remove_api_key, :location, :timeout_seconds, :json_mode,
        :monthly_cost_cap, :responses_api, :vector_store, :streaming, :exact_base_url, :max_retries,
        :parallel_requests, :probe_check, :agent, :extra_headers, :remove_extra_headers,
        agent_settings: %i[agent_id allowed_emails]
      )
      remove_key = permitted.delete(:remove_api_key) == "1"
      key = permitted.delete(:api_key).to_s.strip
      permitted[:api_key] = nil if remove_key
      permitted[:api_key] = key if !remove_key && key.present? && key != MASKED_KEY

      remove_headers = permitted.delete(:remove_extra_headers) == "1"
      headers = permitted.delete(:extra_headers).to_s.strip
      permitted[:extra_headers] = nil if remove_headers
      permitted[:extra_headers] = parse_headers(headers) if !remove_headers && headers.present?

      if (settings = permitted.delete(:agent_settings))
        emails = settings[:allowed_emails].to_s.split(/[\s,]+/).map(&:downcase).compact_blank
        permitted[:agent_settings] = { "agent_id" => settings[:agent_id].presence, "allowed_emails" => emails }.compact
      end
      permitted[:monthly_cost_cap] = permitted[:monthly_cost_cap].presence if permitted.key?(:monthly_cost_cap)
      permitted[:parallel_requests] = permitted[:parallel_requests].presence if permitted.key?(:parallel_requests)
      permitted
    end

    def parse_headers(text)
      parsed = JSON.parse(text)
      raise JSON::ParserError unless parsed.is_a?(Hash)

      parsed.transform_keys(&:to_s).transform_values(&:to_s)
    rescue JSON::ParserError
      @endpoint.errors.add(:extra_headers, :invalid_json)
      raise ActiveRecord::RecordInvalid, @endpoint
    end

    def feature_names(features) = features.map { t("ai.consent_rows.#{Ai::Routes.row_key(_1)}") }.uniq.to_sentence
end
