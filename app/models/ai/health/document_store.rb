# Checks the store that keeps the documents' vectors, without changing it: OpenAI's is asked for one
# of its stores, and pgvector for its extension and a row of each chunks table. The embedding model
# is checked with the other models (Ai::Health::Probe). Qdrant isn't supported yet, so it has no
# check.
class Ai::Health::DocumentStore
  include Ai::Health::Check

  KEY = "ai/health/document_store".freeze

  # The last check of the store in use: { checked_at:, result: }, or nil.
  def self.last_check
    json = Ai::SharedState.read(KEY)
    return unless json && json["backend"] == backend.to_s

    { checked_at: Time.zone.parse(json["checked_at"]), result: Ai::Health::Result.from_json(json["result"]) }
  rescue RedisClient::Error => error
    Rails.logger.warn("[Ai::Health::DocumentStore] couldn't read the stored check: #{error.class}")
    nil
  end

  def self.backend = Ai::Config.current.vector_store_backend

  def self.checkable? = backend.in?(%i[openai pgvector])

  def self.check!
    result = new.call or return
    Ai::SharedState.write(KEY, { backend:, checked_at: Time.current, result: }, expires_in: Ai::Health::Report::KEPT_FOR)
    result
  end

  def call
    case self.class.backend
    when :openai then check(:document_store, endpoint:) { check_openai }
    when :pgvector then check(:document_store) { check_pgvector }
    end
  end

  private
    def endpoint = @endpoint ||= Ai::Config.current.routes_for(:embed).map(&:endpoint).find(&:vector_store?)

    def check_openai
      raise Failure, :unauthorized unless endpoint&.api_key

      response = Ai::Transport::Http.openai_client(endpoint).vector_stores.list(parameters: { limit: 1 })
      raise Failure, :invalid_response unless response.is_a?(Hash) && response["data"].is_a?(Array)
    end

    # The tables are made when documents are first indexed, so having none yet isn't a failure.
    def check_pgvector
      raise Failure, :extension_not_available unless VectorStore::Pgvector.available?

      connection = ActiveRecord::Base.connection
      VectorStore::Pgvector.tables(connection).each { connection.select_value("SELECT 1 FROM #{connection.quote_table_name(_1)} LIMIT 1") }
    end
end
