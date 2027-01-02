module Family::VectorSearchable
  extend ActiveSupport::Concern

  included do
    # Remember which backend created the store, and the files it never attached, before the
    # dependent destroy removes the documents that recorded them; the store and those files are
    # deleted only after the family deletion commits.
    before_destroy :remember_vector_store_cleanup
    has_many :family_documents, dependent: :destroy
    after_destroy_commit :delete_vector_store
  end

  # Ask for more candidates than we will show: a withheld hit must not use up the caller's limit.
  SEARCH_CANDIDATE_FACTOR = 3
  SEARCH_CANDIDATE_LIMIT = 50

  def ensure_vector_store!
    return vector_store_id if vector_store_id.present?

    adapter = vector_store_adapter
    return nil unless adapter

    response = adapter.create_store(name: "Family #{id} Documents")
    return nil unless response.success?

    if update(vector_store_id: response.data[:id], vector_store_endpoint: adapter.try(:endpoint_url))
      @vector_store_backend = VectorStore.backend_name(adapter)
      vector_store_id
    else
      adapter.delete_store(store_id: response.data[:id]) rescue nil
      nil
    end
  end

  # Ask wider than the caller's limit, then widen again while withheld hits hide readable ones.
  # A single wide request can still be exhausted by restricted rows, so the retry is bounded by
  # SEARCH_CANDIDATE_LIMIT rather than by the first candidate count. Returns the hits and the last
  # adapter response, so a caller that needs the provider error can report it.
  def search_document_hits(query, max_results:, user: nil)
    return [ [], nil ] unless vector_store_id.present?

    adapter = vector_store_adapter
    return [ [], nil ] unless adapter

    limit = [ SEARCH_CANDIDATE_FACTOR * max_results, SEARCH_CANDIDATE_LIMIT ].min
    loop do
      response = adapter.search(store_id: vector_store_id, query:, max_results: limit, family: self, user:)
      return [ [], response ] unless response.success?

      hits = user ? readable_documents(response.data, user, max_results:) : tracked_documents(response.data, max_results:)
      enough = hits.size >= max_results || response.data.size < limit || limit >= SEARCH_CANDIDATE_LIMIT
      return [ hits.first(max_results), response ] if enough

      limit = [ limit * 2, SEARCH_CANDIDATE_LIMIT ].min
    end
  end

  # `user:` filters the hits down to the documents that user may read; pass it whenever a person
  # is asking. The store is family-wide, so the filter is applied here, on the way out.
  def search_documents(query, max_results: 10, user: nil) = search_document_hits(query, max_results:, user:).first

  def readable_documents(results, user, max_results: nil)
    file_ids = results.filter_map { |result| result[:file_id] }.uniq
    return results if file_ids.empty?

    # An allowlist from one query: a hit is shown only with a row that is readable right now.
    # Untracked and restricted rows are both absent, so neither can slip through a second look.
    readable = family_documents.readable_by(user).where(provider_file_id: file_ids)
                               .pluck(:provider_file_id).to_set
    allowed = results.select { |result| result[:file_id].nil? || readable.include?(result[:file_id]) }
    max_results ? allowed.first(max_results) : allowed
  end

  # Without a user (MCP, the tool's own call): every hit Sure has a row for.
  def tracked_documents(results, max_results: nil)
    file_ids = results.filter_map { |result| result[:file_id] }.uniq
    return results if file_ids.empty?

    tracked = family_documents.where(provider_file_id: file_ids).pluck(:provider_file_id).to_set
    allowed = results.select { |result| result[:file_id].nil? || tracked.include?(result[:file_id]) }
    max_results ? allowed.first(max_results) : allowed
  end

  # An upload's search copy goes to the embedding model only while its uploader may use `embed`,
  # their own switch included: a vault upload isn't itself a request for AI, unlike a PDF import
  # (ProcessPdfJob). With no recorded uploader (work queued before uploaders were recorded, or a
  # deleted user), only while someone in the family still has AI on. The switch is read as stored:
  # User#ai_enabled? also asks whether chat is available, which embedding doesn't need.
  def embedding_allowed_for?(uploader)
    if uploader
      uploader.ai_enabled && Ai.available?(:embed, family: self, user: uploader)
    else
      Ai.available?(:embed, family: self) && users.any?(&:ai_enabled)
    end
  end

  def upload_document_later(file, uploader:)
    filename = file.original_filename.to_s
    content_type = file.content_type.presence || Marcel::MimeType.for(name: filename)

    document = family_documents.new(filename:, content_type:, uploader:, status: "pending")
    document.file_size = file.size
    document.file.attach(io: file, filename:, content_type:)
    document.save!

    begin
      return document if IndexFamilyDocumentJob.perform_later(document)
    rescue StandardError => e
      # Sidekiq/Redis can raise instead of returning false, leaving it unknown whether the job
      # was accepted. Either way the pending row is indexed: by that job, or by the scheduled
      # recovery that re-sends a pending row no job has claimed (FamilyDocument.requeue_index_polls).
      DebugLogEntry.capture(
        category: "documents", level: "warn", source: "Family#upload_document_later",
        message: "Couldn't queue indexing for an uploaded document; recovery will retry: #{e.class}",
        family: self, metadata: { family_document_id: document.id }
      )
      return document
    end

    # The queue refused the job: no job will ever index this row.
    document.mark_error!("indexing job could not be queued")
    document.purge_file_if_settled
    false
  end

  def upload_document(file_content:, filename:, metadata: {})
    document = family_documents.new(
      filename: filename,
      content_type: Marcel::MimeType.for(name: filename),
      file_size: file_content.bytesize,
      account_id: accounts.where(id: metadata.to_h["account_id"]).pick(:id),
      metadata: (metadata || {}).dup
    )

    index_document(document, file_content:)
  end

  def index_document(document, file_content:)
    adapter = vector_store_adapter
    return nil unless adapter

    store_id = ensure_vector_store!
    return nil unless store_id

    response = adapter.upload_file(
      store_id: store_id,
      file_content: file_content,
      filename: document.filename,
      family: self
    )

    metadata = document.metadata.to_h.except("indexing_since").merge("vector_store" => VectorStore.backend_name(adapter))

    # A failed compensating deletion leaves an uploaded file with no store attachment. Keep its
    # id in an error row so a later remove_file, or deleting the family, can still delete it. The
    # upload still failed: the row is not a search copy, so a later upload can try again.
    unless response.success?
      error = response.error
      return nil unless error.is_a?(VectorStore::UploadCleanupError)

      write_index_result(document, adapter, store_id, error.file_id,
        provider_file_id: error.file_id,
        status: "error",
        metadata: metadata.merge("upload_error" => "attachment and cleanup failed",
                                 "cleanup_error" => error.cleanup_error.class.name))
      return nil
    end

    # An OpenAI store indexes in the background: the document is `processing` until
    # VectorStore::IndexStatusJob records the outcome, not `ready` before it can be found.
    write_index_result(document, adapter, store_id, response.data[:file_id],
      provider_file_id: response.data[:file_id],
      status: response.data[:status] || "ready",
      metadata:)
  end

  def remove_document(family_document)
    adapter = document_adapter(family_document)
    return false unless adapter && vector_store_id.present? && family_document.provider_file_id.present?

    response = adapter.remove_file(
      store_id: vector_store_id,
      file_id: family_document.provider_file_id
    )

    return false unless response.success?

    family_document.destroy
    true
  end

  # The backend that accepted the document, which can differ from the configured one.
  def document_adapter(document) = store_adapter(document.metadata.to_h["vector_store"].presence || vector_store_backend)

  def delete_vector_store
    return if vector_store_id.blank?

    adapter = VectorStore.adapter_for(@vector_store_backend, endpoint_url: vector_store_endpoint)
    unless adapter
      Rails.logger.warn("[Family] no #{@vector_store_backend || 'configured'} vector store adapter to delete store #{vector_store_id} for family #{id}")
      return
    end

    # The store lists only attached files, so files whose attachment failed are deleted by id.
    Array(@unattached_file_ids).each do |file_id|
      removed = adapter.remove_file(store_id: vector_store_id, file_id:).success?
      Rails.logger.warn("[Family] couldn't delete unattached file #{file_id} for family #{id}") unless removed
    rescue StandardError => error
      Rails.logger.warn("[Family] couldn't delete unattached file #{file_id} for family #{id}: #{error.class}")
    end

    response = adapter.delete_store(store_id: vector_store_id)
    Rails.logger.warn("[Family] couldn't delete vector store for family #{id}") unless response.success?
  rescue StandardError => error
    Rails.logger.warn("[Family] couldn't delete vector store for family #{id}: #{error.class}")
  end

  private

    # The provider has the file now, so a row must record it: when the row can't be saved, the
    # file is removed. The poll is queued after the status commits, by after_create_commit for a
    # new row and here for a pending one.
    def write_index_result(document, adapter, store_id, file_id, **attributes)
      pending_row = document.persisted?
      begin
        document.update!(**attributes)
      rescue StandardError
        remove_unrecorded_file(adapter, store_id, file_id)
        raise
      end
      document.poll_index_later if pending_row && document.status == "processing"
      document
    end

    # The provider accepted a file that no row records: nothing could delete it later.
    def remove_unrecorded_file(adapter, store_id, file_id)
      begin
        removed = adapter.remove_file(store_id:, file_id:).success?
      rescue StandardError => cleanup_error
        removed = false
      end
      Rails.logger.warn("[Family] couldn't remove unrecorded file #{file_id}: #{cleanup_error&.class || 'unsuccessful response'}") unless removed
    end

    def remember_vector_store_cleanup
      @vector_store_backend = vector_store_backend
      @unattached_file_ids = family_documents.unattached.pluck(:provider_file_id)
    end

    # The configured backend for a new store. An existing store stays on the backend, and the
    # server, that created it, whatever is configured now.
    def vector_store_adapter = vector_store_id.present? ? store_adapter(vector_store_backend) : VectorStore.adapter

    # The backend that created the store: OpenAI when its server is recorded, otherwise the one its
    # newest document recorded. nil (before either was recorded) means the configured backend.
    def vector_store_backend
      return "openai" if vector_store_endpoint.present?

      family_documents.where("metadata->>'vector_store' IS NOT NULL").order(created_at: :desc)
                      .pick(Arel.sql("metadata->>'vector_store'"))
    end

    # An OpenAI store from before its server was recorded is pinned on first use to the server that
    # reaches it, which after the upgrade is its creator.
    def store_adapter(backend)
      VectorStore.adapter_for(backend, endpoint_url: vector_store_endpoint).tap do |adapter|
        update_column(:vector_store_endpoint, adapter.endpoint_url) if adapter.is_a?(VectorStore::Openai) && vector_store_endpoint.blank?
      end
    end
end
