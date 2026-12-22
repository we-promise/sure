# Search inside documents. Every family admin sees whether it works and what it sends; whoever
# manages the server also chooses the store, which decides the rest: this server's database takes
# pieces of text from one embedding model (vectors from two live in different spaces), and a
# provider that keeps documents takes whole files and embeds them itself.
class Settings::Ai::DocumentsController < Settings::Ai::BaseController
  before_action :require_instance_settings_manager, :require_editable, only: :update

  # What keeps documents on a provider that has no embedding model listed yet: such a store does its
  # own embedding, but the `embed` list needs an entry on it.
  STORE_MODEL = { name: "text-embedding-3-small", capabilities: %w[embedding], embedding_dimensions: 1536 }.freeze

  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_documents"), nil ])
    @counts = Current.family.family_documents.search_copies.where.not(id: Current.family.older_documents.select(:id)).group(:status).count
    @current = AiRoute.includes(ai_model: :ai_endpoint).find_by(feature: "embed")&.ai_model
    @ready = @current.present? && (ai_config.vector_store_backend == :openai || (ai_config.vector_store_backend == :pgvector && VectorStore::Pgvector.available?))
    return unless Current.user.manages_instance_settings?

    @health = Ai::Health.new
    @embedding_models = AiModel.includes(:ai_endpoint).order(:name).select { _1.capable?(:embedding) && !_1.ai_endpoint.vector_store? }
    @store_endpoints = AiEndpoint.where(vector_store: true, agent: false).order(:name)
    @store = params.fetch(:store) { current_store }
    @chosen = chosen_model
    @provider = chosen_store_endpoint || (@chosen.ai_endpoint if @chosen && @store == "pgvector")
    @unsaved = @store.present? && (@store != current_store || @chosen != @current)
    @spent = Ai::Spend.by_endpoint([ @provider.name ])[@provider.name].to_f if @provider
    @chunks = VectorStore::Pgvector.summary.sum { _1[:chunks] }
  end

  def update
    provider = params[:store].to_s[/\Aendpoint:(.+)\z/, 1]
    endpoint = AiEndpoint.find_by(id: provider, vector_store: true, agent: false) if provider
    chosen = params[:ai_model_id].presence
    model = AiModel.find_by(id: chosen) if chosen && params[:store] == "pgvector"
    # A provider or model deleted since the form loaded isn't a choice of none.
    return refuse(".model_gone") if (provider && endpoint.nil?) || (params[:store] == "pgvector" && chosen && model.nil?)
    return refuse(".model_missing") if params[:store] == "pgvector" && chosen.nil?

    threshold = share_param(params[:search_threshold])
    return refuse(".invalid_threshold") if threshold == :invalid

    Ai::ConfigEdit.call do
      model = store_model(endpoint) if endpoint
      model&.update!(search_threshold: threshold) if threshold
      AiRoute.where(feature: "embed").delete_all
      AiRoute.new(feature: "embed", position: 0, ai_model: model).save!(context: :page) if model
      Setting.vector_store_backend = endpoint ? "openai" : ("pgvector" if model)
    end
    redirect_to settings_ai_documents_path, notice: t(".saved")
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    redirect_to settings_ai_documents_path(store: params[:store]), alert: error_message(e)
  end

  # What the household keeps once its files are indexed.
  def retention
    Current.family.update!(params.require(:family).permit(:ai_keep_document_files, :ai_keep_statement_files))
    redirect_to settings_ai_documents_path, notice: t(".saved")
  end

  def reindex
    return redirect_to(settings_ai_documents_path, alert: t(".unavailable")) unless Current.family.embedding_allowed?

    OlderDocumentsJob.perform_later(Current.family, "reindex")
    redirect_to settings_ai_documents_path, notice: t(".queued")
  end

  def delete_older
    OlderDocumentsJob.perform_later(Current.family, "delete")
    redirect_to settings_ai_documents_path, notice: t(".queued")
  end

  private
    def current_store
      case ai_config.vector_store_backend
      when :openai then "endpoint:#{@current.ai_endpoint_id}" if @current
      when :pgvector then "pgvector"
      end
    end

    def chosen_store_endpoint = @store_endpoints.find { @store == "endpoint:#{_1.id}" }

    # The model picked in the form, saved or not. A provider that keeps documents has none to pick.
    def chosen_model
      return (@store == current_store ? @current : embedding_model_of(chosen_store_endpoint)) unless @store == "pgvector"

      @embedding_models.find { _1.id == params[:ai_model_id] } || (@current if @embedding_models.include?(@current))
    end

    def store_model(endpoint)
      embedding_model_of(endpoint) || endpoint.ai_models.create!(STORE_MODEL)
    end

    def embedding_model_of(endpoint) = endpoint&.ai_models&.order(:created_at)&.find { _1.capable?(:embedding) }

    def refuse(reason) = redirect_to(settings_ai_documents_path(store: params[:store]), alert: t(reason))
end
