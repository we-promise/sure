module Family::VectorSearchable
  extend ActiveSupport::Concern

  included do
    # Remember which backend created the store, and the files it never attached, before the
    # dependent destroy removes the documents that recorded them; the store and those files are
    # deleted only after the family deletion commits.
    before_destroy :remember_vector_store_cleanup
    has_many :family_documents, dependent: :destroy
    # The files stored while they were kept stay (AccountStatement#keeps_original_file?).
    before_save -> { self.ai_statement_files_dropped_since = Time.current }, if: -> { will_save_change_to_ai_keep_statement_files?(to: false) }
    after_destroy_commit :delete_vector_store
  end

  # Where a search copy is: what each document's metadata records about its store.
  STORE_KEYS = %w[vector_store store_id endpoint_url indexed_with family_key].freeze

  # Ask for more candidates than we will show: a withheld hit must not use up the caller's limit.
  SEARCH_CANDIDATE_FACTOR = 3
  SEARCH_CANDIDATE_LIMIT = 50

  INDEXING_FAILURE_KEPT_FOR = 7.days

  # The store for the embedding model and key the family's `embed` route uses now. A changed model,
  # key or store starts a new one: the copies in the one before stay, and aren't searched, until a
  # family admin re-indexes or deletes them (older_documents).
  def ensure_vector_store!
    identity = Ai::Embeddings.identity(self)
    return nil unless identity

    adopt_unlabelled_store!
    return vector_store_id if vector_store_id.present? && vector_store_identity == identity

    adapter = vector_store_adapter
    return nil unless adapter

    replaced = vector_store_id
    response = adapter.create_store(name: "Family #{id} Documents")
    unless response.success?
      note_indexing_failure(response.error)
      return nil
    end

    # Another job can have started the new store meanwhile: its copies are there, so this one goes.
    saved = with_lock do
      vector_store_id == replaced &&
        update(vector_store_id: response.data[:id], vector_store_endpoint: adapter.try(:endpoint_url), vector_store_identity: identity)
    end
    return vector_store_id if saved

    adapter.delete_store(store_id: response.data[:id]) rescue nil
    vector_store_id if vector_store_identity == identity
  end

  # Whether search has a store to read: one made with the embedding model and key in use now.
  def current_vector_store?
    return false if vector_store_id.blank?

    adopt_unlabelled_store!
    vector_store_identity.present? && vector_store_identity == Ai::Embeddings.identity(self)
  end

  # Search copies made with another embedding model, key or store than the one in use now: kept,
  # and not searched, until a family admin re-indexes or deletes them. Going back to an earlier model
  # starts a new store, so its own earlier copies are older ones too.
  def older_documents
    adopt_unlabelled_store!
    identity = Ai::Embeddings.identity(self)
    labelled = family_documents.where("provider_file_id IS NOT NULL OR status = 'unreadable'").where("metadata ? 'indexed_with'")
                              .where.not(id: waiting_older_copies)
    return labelled.none unless identity

    labelled.where("metadata->>'indexed_with' <> ? OR metadata->>'store_id' <> ?", identity, vector_store_id.to_s)
  end

  # Ask wider than the caller's limit, then widen again while withheld hits hide readable ones.
  # A single wide request can still be exhausted by restricted rows, so the retry is bounded by
  # SEARCH_CANDIDATE_LIMIT rather than by the first candidate count. Returns the hits and the last
  # adapter response, so a caller that needs the provider error can report it.
  def search_document_hits(query, max_results:, user: nil)
    return [ [], nil ] unless current_vector_store?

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

  # Uploads get a search copy while the family's Documents row is on, whoever uploaded them: the
  # row is the household's decision, and a member's own switch covers only what they ask for.
  def embedding_allowed? = Ai.available?(:embed, family: self)

  # Makes the search copies of the stored statements that have none, after Documents is turned on.
  def index_stored_statements_later
    IndexStoredStatementsJob.perform_later(self)
  end

  # Re-indexes the older copies, and indexes the stored statements that have none.
  def reindex_documents_later
    Ai::SharedState.delete(indexing_failure_key)
    OlderDocumentsJob.perform_later(self, "reindex")
  end

  # Why a document couldn't be indexed since the last re-index was started, with the store and model
  # in use now: { "error" => an Ai::Error's name, or nil }. Nil when nothing failed.
  def indexing_failure
    failure = Ai::SharedState.read(indexing_failure_key)
    failure if failure && failure["identity"] == Ai::Embeddings.identity(self)
  rescue RedisClient::Error => error
    Rails.logger.warn("[Family] couldn't read the indexing failure for family #{id}: #{error.class}")
    nil
  end

  def note_indexing_failure(error = nil)
    known = Ai::Error.from_exception(error.try(:original) || error)
    Ai::SharedState.write(indexing_failure_key, { identity: Ai::Embeddings.identity(self), error: known&.class&.name&.demodulize },
                          expires_in: INDEXING_FAILURE_KEPT_FOR)
  rescue RedisClient::Error => failure
    Rails.logger.warn("[Family] couldn't record the indexing failure for family #{id}: #{failure.class}")
  end

  # Stored statements with a file and no search copy, in any store. An unreadable one has its
  # record, so it isn't among them.
  def unindexed_statements
    indexed = family_documents.search_copies.where("metadata->>'account_statement_id' IS NOT NULL")
                              .select(Arel.sql("(metadata->>'account_statement_id')::uuid"))
    account_statements.joins(:original_file_attachment).where.not(id: indexed)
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

    metadata = document.metadata.to_h.except("indexing_since").merge(store_metadata(adapter, store_id)).compact

    # A failed compensating deletion leaves an uploaded file with no store attachment. Keep its
    # id in an error row so a later remove_file, or deleting the family, can still delete it. The
    # upload still failed: the row is not a search copy, so a later upload can try again.
    unless response.success?
      error = response.error
      if error.is_a?(VectorStore::UnreadableError)
        document.update!(status: "unreadable", metadata:)
        return document
      end

      note_indexing_failure(error)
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
    # An unreadable file the store never took: only its row records it.
    return family_document.destroy.present? if family_document.status == "unreadable" && family_document.provider_file_id.nil?

    adapter = document_adapter(family_document)
    store_id = document_store_id(family_document)
    return false unless adapter && store_id.present? && family_document.provider_file_id.present?

    response = adapter.remove_file(store_id:, file_id: family_document.provider_file_id)
    return false unless response.success?

    family_document.destroy
    true
  end

  # The store, server and key that accepted the document, which can differ from the ones in use now.
  # nil when that server, or the family's key on it, is gone.
  def document_adapter(document)
    adopt_unlabelled_store!
    metadata = document.metadata.to_h
    VectorStore.adapter_for(metadata["vector_store"].presence || vector_store_backend,
                            endpoint_url: metadata["endpoint_url"].presence || vector_store_endpoint,
                            family: (self if metadata["family_key"]))
  end

  def document_store_id(document) = document.metadata.to_h["store_id"].presence || vector_store_id

  # The file a document can be sent again from: its own upload when kept, or its statement's.
  def kept_file(document)
    return document.file if document.file.attached?

    statement = account_statements.find_by(id: document.metadata.to_h["account_statement_id"])
    statement.original_file if statement&.original_file&.attached?
  end

  # Moves an older copy into the store in use now. The new copy is made and recorded on the same
  # row before the old one is deleted, so a failure leaves the older copy as it was. A store that
  # indexes in the background says later how it went, so until then the older file has a row of its
  # own (settle_older_copy).
  # Returns :reindexed, :not_kept (no file to send again), :unreadable (still nothing to read) or :failed.
  def reindex_document(document)
    file = kept_file(document)
    return :not_kept unless file

    older = { adapter: document_adapter(document), store_id: document_store_id(document), file_id: document.provider_file_id,
              metadata: document.metadata.to_h }
    adapter = vector_store_adapter
    store_id = ensure_vector_store!
    return :failed unless adapter && store_id

    response = adapter.upload_file(store_id:, file_content: file.download, filename: document.filename, family: self)
    metadata = document.metadata.to_h.except("cleanup_error", "upload_error", "moving_since").merge(store_metadata(adapter, store_id)).compact
    unless response.success?
      # An older copy that was unreadable too has nothing worth keeping.
      if response.error.is_a?(VectorStore::UnreadableError) && document.status == "unreadable"
        document.update!(provider_file_id: nil, metadata:)
        remove_older_file(document, **older) if older[:file_id]
        return :unreadable
      end

      note_indexing_failure(response.error)
      # A file the store has but couldn't attach or delete: its id is kept, so it can be deleted later.
      if (error = response.error).is_a?(VectorStore::UploadCleanupError)
        keep_older_row(document, { file_id: error.file_id, metadata: store_metadata(adapter, store_id) }, "cleanup_error" => error.cleanup_error.class.name)
      end
      return :failed
    end

    status = response.data[:status] || "ready"
    waiting = status == "processing"
    write_index_result(document, adapter, store_id, response.data[:file_id],
      replaces: (older.merge(status: document.status) if waiting && older[:file_id]),
      provider_file_id: response.data[:file_id], status:, metadata:)
    remove_older_file(document, **older) if older[:file_id] && !waiting
    :reindexed
  end

  # Once a re-indexed document's store says how it went (VectorStore::IndexStatusJob): deletes the
  # older copy when the new one can be found, or neither can be read, else puts it back in the new
  # one's place.
  def settle_older_copy(document)
    older = family_documents.where("metadata ? 'older_status'").find_by("metadata->>'older_copy_of' = ?", document.id) or return
    if document.status == "ready" || [ document.status, older.metadata["older_status"] ].uniq == [ "unreadable" ]
      previous = { adapter: document_adapter(older), store_id: document_store_id(older), file_id: older.provider_file_id, metadata: older.metadata }
      older.destroy!
      return remove_older_file(document, **previous)
    end

    note_indexing_failure
    failed = { adapter: document_adapter(document), store_id: document_store_id(document), file_id: document.provider_file_id,
               metadata: document.metadata.to_h }
    transaction do
      document.update!(provider_file_id: older.provider_file_id, status: older.metadata["older_status"],
                       metadata: document.metadata.to_h.except(*STORE_KEYS, "error").merge(older.metadata.slice(*STORE_KEYS)))
      older.destroy!
    end
    remove_older_file(document, **failed)
  end

  # Deletes an older copy from the store that holds it. A copy whose server, or the family's key on
  # it, is gone can't be reached: its row goes, and the file is logged for support.
  def delete_older_document(document)
    older = { adapter: document_adapter(document), store_id: document_store_id(document), file_id: document.provider_file_id }
    return false unless older[:adapter] ? remove_document(document) : document.destroy

    log_unremoved_file(**older.except(:adapter)) unless older[:adapter] || older[:file_id].nil?
    delete_emptied_store(**older.except(:file_id))
    true
  end

  # Every store the family's documents went to: the current one and any an older embedding model
  # or key used.
  def delete_vector_store
    Array(@vector_stores).each { delete_store(**_1) }
  end

  private
    def indexing_failure_key = "documents/indexing_failure/#{id}"

    def store_metadata(adapter, store_id)
      { "vector_store" => VectorStore.backend_name(adapter), "store_id" => store_id, "endpoint_url" => adapter.try(:endpoint_url),
        "indexed_with" => vector_store_identity, "family_key" => Ai::Embeddings.family_key?(self) }
    end

    # The re-indexed row records the new copy now, so an older file the store wouldn't delete is
    # kept on a row of its own, never attached to a search: Delete older copies, or deleting the
    # family, removes it by id. A store that can't be reached any more is only logged.
    def remove_older_file(document, adapter:, store_id:, file_id:, metadata:)
      return log_unremoved_file(store_id:, file_id:) unless adapter

      error = begin
        adapter.remove_file(store_id:, file_id:).success? ? nil : "unsuccessful response"
      rescue StandardError => e
        e.class.name
      end
      if error
        keep_older_row(document, { file_id:, metadata: }, "cleanup_error" => error)
      else
        delete_emptied_store(adapter:, store_id:)
      end
    rescue StandardError
      log_unremoved_file(store_id:, file_id:)
    end

    # A row for an older file whose document records its new copy, so the file can still be deleted.
    def keep_older_row(document, older, details)
      family_documents.create!(filename: document.filename, provider_file_id: older[:file_id], status: "error",
                               metadata: older[:metadata].slice(*STORE_KEYS).merge("older_copy_of" => document.id).merge(details))
    end

    # Older files whose document's new copy is still being indexed (settle_older_copy).
    def waiting_older_copies
      family_documents.where("metadata ? 'older_status'")
                      .where("metadata->>'older_copy_of' IN (?)", family_documents.where(status: "processing").select("id::text"))
    end

    def log_unremoved_file(store_id:, file_id:)
      DebugLogEntry.capture(category: "documents", level: "warn", message: "Couldn't delete an older document copy",
                            source: "Family::VectorSearchable", family: self, metadata: { store_id:, file_id: })
    end

    # An older store that no document uses any more.
    def delete_emptied_store(adapter:, store_id:)
      return if adapter.nil? || store_id.blank? || store_id == vector_store_id
      return if family_documents.where("metadata->>'store_id' = ?", store_id).exists?

      adapter.delete_store(store_id:)
    rescue StandardError => error
      Rails.logger.warn("[Family] couldn't delete older vector store #{store_id} for family #{id}: #{error.class}")
    end

    # The provider has the file now, so a row must record it: when the row can't be saved, the
    # file is removed. The poll is queued after the status commits, by after_create_commit for a
    # new row and here for a pending one. `replaces` is the older copy to keep until then, saved
    # together with the new one, so no other job sees it without the copy it waits for.
    def write_index_result(document, adapter, store_id, file_id, replaces: nil, **attributes)
      pending_row = document.persisted?
      begin
        transaction do
          keep_older_row(document, replaces, "older_status" => replaces[:status]) if replaces
          document.update!(**attributes)
        end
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

    # Each store, with what reaches it and the files never attached to it, before the dependent
    # destroy removes the documents that recorded them; deleted after the family's deletion commits.
    def remember_vector_store_cleanup
      adopt_unlabelled_store!
      documents = family_documents.where.not(provider_file_id: nil).to_a
      stores = documents.group_by { document_store_id(_1) }.filter_map do |store_id, held|
        next if store_id.blank?

        { store_id:, adapter: document_adapter(held.first), unattached: held.select { _1.metadata.to_h["cleanup_error"].present? }.map(&:provider_file_id) }
      end
      if vector_store_id.present? && stores.none? { _1[:store_id] == vector_store_id }
        # With no document to say so, only the store in use now is known to be on the family's own key.
        adapter = current_vector_store? ? vector_store_adapter : VectorStore.adapter_for(vector_store_backend, endpoint_url: vector_store_endpoint)
        stores << { store_id: vector_store_id, adapter:, unattached: [] }
      end
      @vector_stores = stores
    end

    def delete_store(store_id:, adapter:, unattached:)
      unless adapter
        Rails.logger.warn("[Family] no vector store adapter to delete store #{store_id} for family #{id}")
        return
      end

      # The store lists only attached files, so files whose attachment failed are deleted by id.
      unattached.each do |file_id|
        removed = adapter.remove_file(store_id:, file_id:).success?
        Rails.logger.warn("[Family] couldn't delete unattached file #{file_id} for family #{id}") unless removed
      rescue StandardError => error
        Rails.logger.warn("[Family] couldn't delete unattached file #{file_id} for family #{id}: #{error.class}")
      end

      response = adapter.delete_store(store_id:)
      Rails.logger.warn("[Family] couldn't delete vector store #{store_id} for family #{id}") unless response.success?
    rescue StandardError => error
      Rails.logger.warn("[Family] couldn't delete vector store #{store_id} for family #{id}: #{error.class}")
    end

    # The store for the `embed` route in use now, on the family's key when it holds one.
    def vector_store_adapter = VectorStore.adapter(family: self)

    # The backend of a store made before stores recorded their identity: OpenAI when its server is
    # recorded, otherwise the one its newest document recorded.
    def vector_store_backend
      return "openai" if vector_store_endpoint.present?

      family_documents.where("metadata->>'vector_store' IS NOT NULL").order(created_at: :desc)
                      .pick(Arel.sql("metadata->>'vector_store'"))
    end

    # A store from before stores recorded the model and key they were made with is labelled on first
    # use: with the identity in use now when the store in use now is the same one (nothing else could
    # have indexed it), otherwise as an older store. Its documents record where they are.
    def adopt_unlabelled_store!
      return if vector_store_id.blank? || vector_store_identity.present?

      backend = vector_store_backend
      identity = Ai::Embeddings.identity(self)
      label = identity && store_in_use?(backend) ? identity : "older:#{backend}"
      # Fixed now: a store whose server wasn't recorded is on the one these documents reach today.
      endpoint = vector_store_endpoint || VectorStore.adapter_for(backend).try(:endpoint_url)
      family_documents.where.not(provider_file_id: nil).where("metadata->>'indexed_with' IS NULL").find_each do |document|
        document.update_columns(metadata: document.metadata.to_h.reverse_merge(
          "indexed_with" => label, "store_id" => vector_store_id, "endpoint_url" => endpoint, "vector_store" => backend
        ).compact)
      end
      update_columns(vector_store_identity: label, vector_store_endpoint: endpoint)
    end

    # An OpenAI store lives on one server: a store whose server wasn't recorded is taken to be on
    # the one in use. It was made with the server's key, so a household's own can't reach it.
    def store_in_use?(backend)
      current = vector_store_adapter
      return false unless current && (backend.nil? || backend == VectorStore.backend_name(current))
      return false if current.is_a?(VectorStore::Openai) && Ai::Embeddings.family_key?(self)

      backend != "openai" || vector_store_endpoint.blank? || vector_store_endpoint == current.endpoint_url
    end
end
