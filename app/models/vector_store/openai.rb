# Adapter that delegates to OpenAI's hosted vector-store and file-search APIs, on the `embed`
# route's vector-store endpoint. OpenAI chunks, embeds and retrieves; Sure uploads files and
# searches.
#
# - A file is uploaded under the document's own name, which search results show the model.
# - Indexing is asynchronous: an upload answers `processing`, and VectorStore::IndexStatusJob
#   records the outcome.
# - Removing a file, or the store, deletes it from the Files API too, where it would otherwise
#   stay after the document or the family is gone.
class VectorStore::Openai < VectorStore::Base
  # The client for a store created on `endpoint_url` (Family#vector_store_endpoint), found among
  # every configured OpenAI-compatible endpoint, so a switch to pgvector or a new embed route still
  # reaches it. nil when that server is no longer configured: the store's id means nothing to
  # another. Without a URL (an old store) it's the embed route's endpoint, else the OpenAI one.
  # family: for a store made on the family's own key, which only that key reaches; nil without one.
  def self.for_store(endpoint_url, family: nil)
    endpoints = Ai::Config.current.endpoints.select { _1.protocol == :compatible && (_1.api_key || family) }
    matching = if endpoint_url.present?
      endpoints.select { Ai::Transport::Http.same_url?(Ai::Transport::Http.openai_base(_1), endpoint_url) }
    else
      Array(Ai::Config.current.routes_for(:embed).map(&:endpoint).find { _1.vector_store? && _1.api_key } ||
        endpoints.find { _1.name.in?(%w[openai openai_compatible]) })
    end
    return matching.first&.then { new(endpoint: _1) } unless family

    # Two endpoints can share an address: the one the family holds a key on is the store's.
    credential = family.ai_endpoint_credentials.includes(:ai_endpoint).find { |held| matching.any? { _1.name == held.ai_endpoint.name } && held.api_key.present? }
    new(endpoint: matching.find { _1.name == credential.ai_endpoint.name }.with(api_key: credential.api_key)) if credential
  end

  # The URL the client calls, default included, so an endpoint configured without one is still
  # found by for_store.
  attr_reader :endpoint_url

  def initialize(endpoint:)
    @endpoint_url = Ai::Transport::Http.openai_base(endpoint)
    @client = Ai::Transport::Http.openai_client(endpoint)
  end

  def create_store(name:)
    with_response do
      response = client.vector_stores.create(parameters: { name: name })
      { id: response["id"] }
    end
  end

  def delete_store(store_id:)
    with_response do
      # Try every file, but keep the store (and its attachments) when any deletion fails so a
      # retry can still find the file ids and finish the cleanup.
      failed = file_ids(store_id).reject do |file_id|
        begin
          delete_file(file_id)
          true
        rescue StandardError => e
          Rails.logger.warn("[VectorStore::Openai] couldn't delete file #{file_id}: #{e.class}")
          false
        end
      end

      if failed.any?
        raise VectorStore::Error, "couldn't delete #{failed.size} file(s) from store #{store_id}: #{failed.first(20).join(', ')}"
      end

      client.vector_stores.delete(id: store_id)
    end
  end

  def upload_file(store_id:, file_content:, filename:, **)
    with_response do
      file_id = Dir.mktmpdir do |dir|
        path = File.join(dir, safe_filename(filename))
        File.binwrite(path, file_content)
        client.files.upload(parameters: { file: path, purpose: "assistants" })["id"]
      end

      begin
        client.vector_store_files.create(vector_store_id: store_id, parameters: { file_id: file_id })
      rescue => e
        begin
          delete_file(file_id)
        rescue => cleanup_error
          raise VectorStore::UploadCleanupError.new(file_id:, attachment_error: e, cleanup_error:), cause: e
        end
        raise
      end

      { file_id: file_id, status: "processing" }
    end
  end

  # OpenAI's codes for a file it can't read, whenever it's sent.
  UNREADABLE_CODES = %w[unsupported_file invalid_file].freeze

  # Where OpenAI's indexing of a file stands: { status: ready | processing | unreadable | error,
  # error: }.
  def file_status(store_id:, file_id:)
    with_response do
      file = client.vector_store_files.retrieve(vector_store_id: store_id, id: file_id)
      case file["status"]
      when "in_progress" then { status: "processing" }
      when "completed" then { status: file["usage_bytes"].to_i.zero? ? "unreadable" : "ready" }
      else
        status = file.dig("last_error", "code").in?(UNREADABLE_CODES) ? "unreadable" : "error"
        { status:, error: file.dig("last_error", "message") || file["status"] }
      end
    end
  end

  def remove_file(store_id:, file_id:)
    # Deleting through the Files API also drops the vector-store attachment. Doing that first
    # keeps the attachment discoverable if deletion fails, so a retry can find and remove it.
    with_response { delete_file(file_id) }
  end

  def search(store_id:, query:, max_results: 10, **)
    with_response do
      response = client.vector_stores.search(
        id: store_id,
        parameters: { query: query, max_num_results: max_results, ranking_options: { score_threshold: min_score } }
      )

      (response["data"] || []).filter_map do |result|
        next if result["score"].to_f < min_score

        {
          content: Array(result["content"]).filter_map { |c| c["text"] }.join("\n"),
          filename: result["filename"],
          score: result["score"],
          file_id: result["file_id"]
        }
      end
    end
  end

  private
    attr_reader :client

    def file_ids(store_id)
      ids = []
      after = nil
      loop do
        page = client.vector_store_files.list(vector_store_id: store_id, parameters: { limit: 100, after: }.compact)
        ids.concat(Array(page["data"]).map { _1["id"] })
        break unless page["has_more"] && ids.any?

        after = ids.last
      end
      ids
    end

    # A file already gone is success. Every other failure must reach the caller: otherwise a
    # document row is destroyed (or a store deleted) while its file is still in the Files API.
    def delete_file(file_id)
      client.files.delete(id: file_id)
    rescue Faraday::ResourceNotFound
      nil
    end

    # 200 characters at most, the extension kept: OpenAI tells a file's type by it.
    def safe_filename(filename)
      name = File.basename(filename.to_s).gsub(/[^\w.\- ]/, "_")
      extension = File.extname(name).first(20)
      stem = File.basename(name, extension).first(200 - extension.size)
      stem.present? ? "#{stem}#{extension}" : "document#{extension}"
    end
end
