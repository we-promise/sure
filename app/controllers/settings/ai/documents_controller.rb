# Where document data goes: the one embedding model (the `embed` route takes one, since vectors
# from two models live in different spaces), the score its search results need, and the store
# that keeps the vectors.
class Settings::Ai::DocumentsController < Settings::Ai::BaseController
  instance_wide read_only: %i[show]

  STORES = %w[pgvector qdrant].freeze

  # Qdrant's adapter can't index yet, so it's offered only to an install that already chose it.
  def self.selectable_stores = Setting.vector_store_backend.to_s == "qdrant" ? STORES : %w[pgvector]

  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_documents"), nil ])
    @embedding_models = AiModel.includes(:ai_endpoint).order(:name).select { _1.capable?(:embedding) }
    @current = AiRoute.find_by(feature: "embed")&.ai_model
    @pgvector = VectorStore::Pgvector.summary
    @qdrant_url = Ai::Instrumentation::Redactor.url(VectorStore::Registry.qdrant_url)
    @qdrant_key_set = VectorStore::Registry.qdrant_key_set?
  end

  # A vector store endpoint keeps its own vectors; any other model's go to the chosen store.
  def update
    model = AiModel.includes(:ai_endpoint).find_by(id: params[:ai_model_id].presence)
    # A model deleted since the form loaded isn't a choice of None.
    return redirect_to(settings_ai_documents_path, alert: t(".model_gone")) if model.nil? && params[:ai_model_id].present?

    store = params[:vector_store_backend].to_s
    threshold = share_param(params[:search_threshold])
    return redirect_to(settings_ai_documents_path, alert: t(".invalid_threshold")) if threshold == :invalid

    Ai::ConfigEdit.call do
      model&.update!(search_threshold: threshold) if threshold
      AiRoute.where(feature: "embed").delete_all
      AiRoute.new(feature: "embed", position: 0, ai_model: model).save!(context: :page) if model
      Setting.vector_store_backend =
        if model.nil? then nil
        elsif model.ai_endpoint.vector_store? then "openai"
        else self.class.selectable_stores.include?(store) ? store : "pgvector"
        end
    end
    redirect_to settings_ai_documents_path, notice: t(".saved")
  rescue ActiveRecord::RecordInvalid, Ai::Config::Structure::Invalid => e
    redirect_to settings_ai_documents_path, alert: error_message(e)
  end
end
