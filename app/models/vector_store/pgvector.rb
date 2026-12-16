# Adapter that stores embeddings locally in PostgreSQL using the pgvector extension.
#
# This keeps all data on your own infrastructure — no external vector-store
# service required. You still need an embedding provider (e.g. OpenAI, or a
# local model served via an OpenAI-compatible endpoint such as Ollama) to turn
# text into vectors before insertion and at query time.
#
# Requirements:
#   - PostgreSQL with the `vector` extension enabled (use pgvector/pgvector Docker image)
#   - An embedding model on the `embed` route (EMBEDDING_URI_BASE / EMBEDDING_MODEL),
#     called through Ai::Embeddings
#
# Chunks live in one table per vector size (vector_store_chunks_<dimensions>), created on first use,
# so an embedding model of another size indexes into its own table and the chunks of the one
# before stay where they are until the family re-indexes or deletes them.
class VectorStore::Pgvector < VectorStore::Base
  include VectorStore::Embeddable

  PGVECTOR_SUPPORTED_EXTENSIONS = (VectorStore::Embeddable::TEXT_EXTENSIONS + [ ".pdf" ]).uniq.freeze

  TABLE_PREFIX = "vector_store_chunks_"

  def self.table_name(dimensions = VectorStore.embedding_dimensions) = "#{TABLE_PREFIX}#{Integer(dimensions)}"

  # Every chunks table, one per vector size.
  def self.tables(connection = ActiveRecord::Base.connection) = connection.tables.grep(/\A#{TABLE_PREFIX}\d+\z/).sort

  # True when this adapter can actually operate: a chunks table already
  # exists, or the server has the pgvector extension available so
  # ensure_schema! can provision one on first use. The Registry consults this
  # before building the adapter, so an install without pgvector degrades to
  # the assistant's friendly "provider_not_configured" message instead of
  # raising raw PG errors mid-chat.
  def self.available?
    conn = ActiveRecord::Base.connection
    return true if tables(conn).any?

    conn.select_value(
      "SELECT 1 FROM pg_available_extensions WHERE name = 'vector' LIMIT 1"
    ).present?
  rescue StandardError
    false
  end

  # What the Documents page shows: each table's vector size and how many chunks it holds.
  def self.summary
    conn = ActiveRecord::Base.connection
    tables(conn).map do |table|
      { dimensions: table.delete_prefix(TABLE_PREFIX).to_i, chunks: conn.select_value("SELECT COUNT(*) FROM #{conn.quote_table_name(table)}").to_i }
    end
  rescue ActiveRecord::ActiveRecordError
    []
  end

  # dimensions: the size of the vectors this adapter writes and searches, the `embed` route's
  # model's by default.
  def initialize(dimensions: VectorStore.embedding_dimensions)
    super()
    @dimensions = Integer(dimensions)
    @table = self.class.table_name(@dimensions)
  end

  attr_reader :dimensions, :table

  def supported_extensions
    PGVECTOR_SUPPORTED_EXTENSIONS
  end

  def create_store(name:)
    with_response do
      { id: SecureRandom.uuid }
    end
  end

  # Across every table: a store's older chunks may be of another size.
  def delete_store(store_id:)
    with_response do
      self.class.tables(connection).sum do |table|
        connection.exec_delete(
          "DELETE FROM #{quoted(table)} WHERE store_id = $1",
          "VectorStore::Pgvector DeleteStore",
          [ bind_param("store_id", store_id) ]
        )
      end
    end
  end

  def upload_file(store_id:, file_content:, filename:, family: nil)
    with_response do
      ensure_schema!
      text = extract_text(file_content, filename)
      raise VectorStore::Error, "Could not extract text from #{filename}" if text.blank?

      chunks = chunk_text(text)
      raise VectorStore::Error, "No chunks produced from #{filename}" if chunks.empty?

      vectors = Ai::Embeddings.index(chunks, family:)
      vectors.each { check_dimensions!(_1) }
      file_id = SecureRandom.uuid
      now = Time.current

      connection.transaction do
        chunks.each_with_index do |chunk_content, index|
          embedding_literal = "[#{vectors[index].join(',')}]"

          connection.exec_insert(
            <<~SQL,
              INSERT INTO #{quoted(table)}
                (id, store_id, file_id, filename, chunk_index, content, embedding, metadata, created_at, updated_at)
              VALUES
                ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
            SQL
            "VectorStore::Pgvector InsertChunk",
            [
              bind_param("id", SecureRandom.uuid),
              bind_param("store_id", store_id),
              bind_param("file_id", file_id),
              bind_param("filename", filename),
              bind_param("chunk_index", index),
              bind_param("content", chunk_content),
              bind_param("embedding", embedding_literal, ActiveRecord::Type::String.new),
              bind_param("metadata", "{}"),
              bind_param("created_at", now),
              bind_param("updated_at", now)
            ]
          )
        end
      end

      { file_id: file_id, status: "ready" }
    end
  end

  def remove_file(store_id:, file_id:)
    with_response do
      self.class.tables(connection).sum do |table|
        connection.exec_delete(
          "DELETE FROM #{quoted(table)} WHERE store_id = $1 AND file_id = $2",
          "VectorStore::Pgvector RemoveFile",
          [
            bind_param("store_id", store_id),
            bind_param("file_id", file_id)
          ]
        )
      end
    end
  end

  def search(store_id:, query:, max_results: 10, family: nil, user: nil)
    with_response do
      ensure_schema!
      query_vector = Ai::Embeddings.query(query, family:, user:)
      check_dimensions!(query_vector)
      vector_literal = "[#{query_vector.join(',')}]"

      results = connection.exec_query(
        <<~SQL,
          SELECT content, filename, file_id,
                 1 - (embedding <=> $1::vector) AS score
          FROM   #{quoted(table)}
          WHERE  store_id = $2
          ORDER  BY embedding <=> $1::vector
          LIMIT  $3
        SQL
        "VectorStore::Pgvector Search",
        [
          bind_param("embedding", vector_literal, ActiveRecord::Type::String.new),
          bind_param("store_id", store_id),
          bind_param("limit", max_results)
        ]
      )

      results.select { _1["score"].to_f >= min_score }.map do |row|
        {
          content: row["content"],
          filename: row["filename"],
          score: row["score"].to_f,
          file_id: row["file_id"]
        }
      end
    end
  end

  private

    # The table fixes the size; a model that returns another one than it declares would only fail
    # in PostgreSQL, with nothing saying why.
    def check_dimensions!(vector)
      return if vector.size == dimensions

      raise Ai::Error::InvalidOutput, "expected #{dimensions} dimensions, got #{vector.size}"
    end

    def quoted(name) = connection.quote_table_name(name)

    # Provisions this size's chunks table on first use. It can't live in schema.rb, because it
    # requires the vector extension and its size comes from the embedding model. Idempotent;
    # memoized per instance.
    def ensure_schema!
      return if @schema_ensured
      if connection.table_exists?(table)
        @schema_ensured = true
        return
      end

      connection.enable_extension("vector") unless connection.extension_enabled?("vector")
      # if_not_exists on the DDL (not a Mutex) is the right concurrency guard
      # here: adapter instances are built per call and never shared across
      # threads, so the realistic race is two *processes* (e.g. web + Sidekiq)
      # provisioning at once. IF NOT EXISTS makes the loser's DDL a no-op
      # instead of a duplicate-relation error.
      connection.create_table(table, id: :uuid, if_not_exists: true) do |t|
        t.string :store_id, null: false
        t.string :file_id, null: false
        t.string :filename
        t.integer :chunk_index, null: false, default: 0
        t.text :content, null: false
        t.column :embedding, "vector(#{dimensions})", null: false
        t.jsonb :metadata, null: false, default: {}
        t.timestamps null: false
      end
      connection.add_index table, :store_id, if_not_exists: true
      connection.add_index table, :file_id, if_not_exists: true
      connection.add_index table, [ :store_id, :file_id, :chunk_index ], unique: true,
        name: "index_#{table}_on_store_file_chunk", if_not_exists: true
      @schema_ensured = true
    rescue StandardError => e
      raise VectorStore::Error, "pgvector store unavailable: #{e.message}"
    end

    def connection
      ActiveRecord::Base.connection
    end

    def bind_param(name, value, type = nil)
      type ||= ActiveModel::Type::Value.new
      ActiveRecord::Relation::QueryAttribute.new(name, value, type)
    end
end
