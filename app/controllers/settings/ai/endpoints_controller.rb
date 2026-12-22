# A provider or agent this server uses: its address, key, models and monthly spending limit. A new
# one starts from a preset (config/ai/presets), which fills its models and the lists of features
# that have none.
class Settings::Ai::EndpointsController < Settings::Ai::BaseController
  instance_wide read_only: %i[show]

  # The choices beside the presets: any OpenAI-compatible, Anthropic or Jev server, and any agent.
  CUSTOM = %w[custom custom_agent].freeze
  AGENT_TIMEOUT_SECONDS = 900

  before_action :set_endpoint, only: %i[show update destroy use_for_chat]

  # The provider picker, then the chosen one's short form.
  def new
    @breadcrumbs = new_breadcrumbs
    # Documents may only need another model on a provider that's here already.
    @existing = AiEndpoint.where(protocol: "compatible", agent: false, vector_store: false).order(:name) if for_documents?
    return render :presets if params[:preset].blank?

    @endpoint = build_endpoint
  rescue KeyError
    redirect_to new_settings_ai_endpoint_path, alert: t(".unknown_preset")
  end

  def create
    @endpoint = build_endpoint
    @endpoint.assign_attributes(endpoint_params)
    fill_custom if CUSTOM.include?(params[:preset])
    Ai::ConfigEdit.call do
      @endpoint.save!(context: :page)
      @endpoint.add_default_routes!
    end
    return redirect_to(new_settings_ai_endpoint_model_path(@endpoint, return_to: params[:return_to]), notice: t(".choose_model", name: @endpoint.name)) if @endpoint.ai_models.empty?

    Ai::ProbeJob.perform_later_for_endpoint(@endpoint.name)
    path = for_documents? ? documents_path_choosing(@endpoint) : return_path || settings_ai_endpoint_path(@endpoint)
    frame_redirect_to path, notice: t(".created", name: @endpoint.name)
  rescue KeyError
    redirect_to new_settings_ai_endpoint_path, alert: t("settings.ai.endpoints.new.unknown_preset")
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    @breadcrumbs = new_breadcrumbs
    flash.now[:alert] = error_message(e)
    render :new, status: :unprocessable_entity
  end

  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_server"), settings_ai_server_path ], [ @endpoint.name_was, nil ])
    @health = Ai::Health.new
    @spent = Ai::Spend.by_endpoint([ @endpoint.name_was ])[@endpoint.name_was].to_f
    @used_by = helpers.features_using(@endpoint)
    @chat_model = @endpoint.ai_models.order(:created_at).find { _1.serves?(:chat) } if !@endpoint.agent? && Ai::ChatFollowers.chat_models.empty?
  end

  def update
    @endpoint.assign_attributes(endpoint_params)
    Ai::ConfigEdit.call { @endpoint.save!(context: :page) }
    Ai::ProbeJob.perform_later_for_endpoint(@endpoint.name)
    redirect_to for_documents? ? documents_path_choosing(@endpoint, chosen_model) : settings_ai_endpoint_path(@endpoint), notice: t(".updated")
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    # Documents shows the saved key again, so a new one must be typed in again.
    key_lost = t("settings.ai.endpoints.form.api_key_not_saved") if @endpoint.api_key_changed? && @endpoint.api_key.present?
    return redirect_to(documents_path_choosing(@endpoint, chosen_model), alert: [ error_message(e), key_lost ].compact.join(" ")) if for_documents?

    flash.now[:alert] = error_message(e)
    show
    render :show, status: :unprocessable_entity
  end

  def destroy
    Ai::ConfigEdit.call do
      Ai::FamilyData.removing(endpoints: AiEndpoint.where(id: @endpoint), source: "Settings::Ai::EndpointsController") { @endpoint.destroy! }
    end
    redirect_to settings_ai_server_path, notice: t(".deleted", name: @endpoint.name)
  end

  # Chat has no model yet: this provider's becomes its first, and the features that follow chat use
  # it too.
  def use_for_chat
    model = @endpoint.ai_models.find(params[:ai_model_id])
    used = Ai::ConfigEdit.call { Ai::ChatFollowers.chat_models.empty? && AiRoute.replace_chat_list!([ { ai_model_id: model.id } ]) }
    Ai::ProbeJob.perform_later_for_endpoint(@endpoint.name)
    redirect_to return_path || helpers.server_models_path(:chat), notice: (t(".done", name: model.name) if used)
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    redirect_to settings_ai_endpoint_path(@endpoint), alert: error_message(e)
  end

  private
    def set_endpoint
      @endpoint = AiEndpoint.find(params[:id])
    end

    # The embedding model chosen on Documents, which stays chosen when its provider is saved there.
    def chosen_model = @endpoint.ai_models.find_by(id: params[:ai_model_id])

    def build_endpoint
      return AiEndpoint.from_preset(params[:preset]) unless CUSTOM.include?(params[:preset])

      agent = params[:preset] == "custom_agent"
      AiEndpoint.new(protocol: "compatible", agent:, **(agent ? { timeout_seconds: AGENT_TIMEOUT_SECONDS } : {}))
    end

    # A custom server is named after its host, and is on this server's own network when its address is http.
    def fill_custom
      @endpoint.name = AiEndpoint.free_name(@endpoint.url_host || "custom") if @endpoint.name.blank?
      @endpoint.location = Ai::Config::Endpoint.location_for(@endpoint.base_url).to_s
    end

    def new_breadcrumbs
      ai_breadcrumbs([ t("breadcrumbs.ai_server"), settings_ai_server_path ], [ t("settings.ai.endpoints.presets.title"), nil ])
    end

    # A blank or masked key keeps the stored one; "Remove the key" clears it. Extra headers are
    # replaced only when new ones are given, since their values can be credentials.
    def endpoint_params
      permitted = params.require(:ai_endpoint).permit(
        :name, :protocol, :base_url, :api_key, :remove_api_key, :own_network, :timeout_seconds, :json_mode,
        :monthly_cost_cap, :responses_api, :vector_store, :streaming, :exact_base_url, :max_retries,
        :parallel_requests, :probe_check, :extra_headers_json, :remove_extra_headers,
        agent_settings: %i[agent_id allowed_emails]
      )
      own_network = permitted.delete(:own_network)
      permitted[:location] = own_network == "1" ? "local" : "cloud" if own_network
      remove_key = permitted.delete(:remove_api_key) == "1"
      key = permitted.delete(:api_key).to_s.strip
      permitted[:api_key] = nil if remove_key
      permitted[:api_key] = key if !remove_key && key.present? && key != MASKED_KEY

      remove_headers = permitted.delete(:remove_extra_headers) == "1"
      permitted.delete(:extra_headers_json) if remove_headers || permitted[:extra_headers_json].blank?
      permitted[:extra_headers] = nil if remove_headers

      if (settings = permitted.delete(:agent_settings))
        emails = settings[:allowed_emails].to_s.split(/[\s,]+/).map(&:downcase).compact_blank
        permitted[:agent_settings] = @endpoint.agent_settings.to_h.merge("allowed_emails" => emails, "agent_id" => settings[:agent_id].presence).compact
      end
      permitted
    end
end
