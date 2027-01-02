require "test_helper"

class Family::VectorSearchableTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @family.update!(vector_store_id: "vs_test")
    @guest = users(:family_member)
  end

  test "search asks for a wider pool and limits only the readable hits it returns" do
    readable = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-tax", status: "ready")
    withheld = @family.family_documents.create!(filename: "stmt.pdf", provider_file_id: "file-stmt", status: "ready",
                                                metadata: { "account_statement_id" => SecureRandom.uuid })
    adapter = stub("adapter")
    adapter.expects(:search).with do |store_id:, max_results:, **|
      store_id == "vs_test" && max_results == 3
    end.returns(VectorStore::Response.new(success?: true, data: [
      { file_id: withheld.provider_file_id, content: "withheld" },
      { file_id: "file-lost", content: "untracked" },
      { file_id: readable.provider_file_id, content: "allowed" }
    ], error: nil))
    @family.stubs(:vector_store_adapter).returns(adapter)
    AccountStatement.stubs(:statement_manager?).with(@guest).returns(false)

    results = @family.search_documents("rent", max_results: 1, user: @guest)

    assert_equal [ "file-tax" ], results.map { _1[:file_id] }
  end

  test "a wider pool is fetched again when withheld hits exhaust the first candidates" do
    readable = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-tax", status: "ready")
    2.times do |i|
      @family.family_documents.create!(filename: "withheld#{i}.pdf", provider_file_id: "file-withheld-#{i}", status: "ready",
                                       metadata: { "account_statement_id" => SecureRandom.uuid })
    end
    withheld = [ "file-withheld-0", "file-withheld-1" ].map { { file_id: _1, content: "withheld" } }
    first = VectorStore::Response.new(success?: true, data: withheld + [ { file_id: "file-lost", content: "untracked" } ], error: nil)
    second = VectorStore::Response.new(success?: true, data: withheld + [ { file_id: readable.provider_file_id, content: "allowed" } ], error: nil)
    limits = []
    adapter = stub("adapter")
    adapter.stubs(:search).with do |store_id:, max_results:, **|
      limits << max_results
      store_id == "vs_test"
    end.returns(first, second)
    @family.stubs(:vector_store_adapter).returns(adapter)
    AccountStatement.stubs(:statement_manager?).with(@guest).returns(false)

    results = @family.search_documents("rent", max_results: 1, user: @guest)

    assert_equal [ "file-tax" ], results.map { _1[:file_id] }
    assert_equal [ 3, 6 ], limits, "the pool widens past the restricted candidates"
  end

  test "upload_document_later keeps the upload on a pending row and queues its indexing job" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")

    document = nil
    assert_enqueued_with(job: IndexFamilyDocumentJob) { document = @family.upload_document_later(file, uploader: users(:family_admin)) }

    assert document.persisted?
    assert_equal users(:family_admin), document.uploader
    assert_equal "notes.txt", document.filename
    assert_equal "pending", document.status
    assert document.file.attached?
    assert_equal "a note", document.file.download
  end

  test "an upload whose enqueue raises is reported as uploaded, and recovery sends it after an hour" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    IndexFamilyDocumentJob.expects(:perform_later).raises(Redis::CannotConnectError)
    DebugLogEntry.expects(:capture).with { |args| args[:source] == "Family#upload_document_later" && args[:family] == @family }

    document = @family.upload_document_later(file, uploader: users(:family_admin))

    assert_equal "pending", document.reload.status
    assert_equal "a note", document.file.download

    resent = []
    IndexFamilyDocumentJob.stubs(:perform_later).with { |arg| resent << arg.id }
    FamilyDocument.requeue_index_polls
    assert_not_includes resent, document.id, "a fresh upload's job may still be queued"

    travel(FamilyDocument::INDEXING_CLAIM_TTL + 1.minute) { FamilyDocument.requeue_index_polls }
    assert_includes resent, document.id
  end

  test "an enqueue that raises after the job already indexed the upload keeps its result" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    IndexFamilyDocumentJob.expects(:perform_later).with do |document|
      document.update!(status: "ready", provider_file_id: "file-1")
      true
    end.raises(Redis::CannotConnectError)

    document = @family.upload_document_later(file, uploader: users(:family_admin))

    assert_equal "ready", document.reload.status
  end

  test "an upload whose job was lost is sent again by recovery and settles with one provider file" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    document = @family.upload_document_later(file, uploader: users(:family_admin))
    clear_enqueued_jobs # the accepted job is lost before it starts
    use_ai_routes
    adapter = stub("adapter")
    adapter.expects(:upload_file).once.returns(
      VectorStore::Response.new(success?: true, data: { file_id: "file-1" }, error: nil)
    )
    Family.any_instance.stubs(:vector_store_adapter).returns(adapter)
    Family.any_instance.stubs(:ensure_vector_store!).returns("vs_test")

    FamilyDocument.requeue_index_polls
    assert_no_enqueued_jobs(only: IndexFamilyDocumentJob)

    travel 2.hours do
      perform_enqueued_jobs(only: IndexFamilyDocumentJob) { FamilyDocument.requeue_index_polls }
      perform_enqueued_jobs(only: IndexFamilyDocumentJob) { FamilyDocument.requeue_index_polls }
    end

    assert_equal "ready", document.reload.status
    assert_equal "file-1", document.provider_file_id
    assert_not document.file.attached?
  end

  test "recovery leaves a pending upload alone while its job holds a live claim" do
    document = @family.family_documents.create!(filename: "notes.txt", status: "pending")
    document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")

    travel 2.hours do
      document.claim_for_indexing!
      FamilyDocument.requeue_index_polls
    end

    assert enqueued_jobs.none? { |job| job[:job] == IndexFamilyDocumentJob && job[:args].first["_aj_globalid"].end_with?(document.id) }
  end

  test "a recovery enqueue that raises is logged, the sweep goes on, and the row waits for the next sweep" do
    first, second = 2.times.map do |i|
      @family.family_documents.create!(filename: "n#{i}.txt", status: "pending", updated_at: 2.hours.ago)
    end
    calls = []
    IndexFamilyDocumentJob.stubs(:perform_later).with do |document|
      calls << document.id
      raise Redis::CannotConnectError if calls.size == 1
      true
    end
    DebugLogEntry.expects(:capture).with { |args| args[:source] == "FamilyDocument#index_again_later" }

    assert_nothing_raised { FamilyDocument.requeue_index_polls }

    assert_equal [ first.id, second.id ].sort, calls.sort
    assert_equal %w[pending pending], [ first.reload.status, second.reload.status ]
  end

  test "upload_document_later fails and purges the staged file when the queue rejects the job" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    IndexFamilyDocumentJob.expects(:perform_later).returns(false)

    result = @family.upload_document_later(file, uploader: users(:family_admin))

    document = @family.family_documents.find_by!(filename: "notes.txt")
    assert_equal false, result
    assert_equal "error", document.status
    assert_match(/could not be queued/, document.metadata["error"])
    assert_not document.file.attached?
  end

  test "indexing a pending row records processing and queues its poll after the write" do
    document = @family.family_documents.create!(filename: "notes.txt", status: "pending")
    adapter = stub("adapter")
    adapter.expects(:upload_file).with do |store_id:, file_content:, filename:, family:|
      store_id == "vs_test" && file_content == "x" && filename == "notes.txt" && family == @family
    end.returns(VectorStore::Response.new(success?: true, data: { file_id: "file-1", status: "processing" }, error: nil))
    @family.stubs(:vector_store_adapter).returns(adapter)
    @family.stubs(:ensure_vector_store!).returns("vs_test")

    assert_enqueued_with(job: VectorStore::IndexStatusJob) { @family.index_document(document, file_content: "x") }
    assert_equal "processing", document.reload.status
    assert_equal "file-1", document.provider_file_id
  end

  test "a rejected poll enqueue leaves the committed row processing with its file" do
    adapter = stub("adapter")
    adapter.stubs(:upload_file).returns(
      VectorStore::Response.new(success?: true, data: { file_id: "file-1", status: "processing" }, error: nil)
    )
    adapter.expects(:remove_file).never
    @family.stubs(:vector_store_adapter).returns(adapter)
    @family.stubs(:ensure_vector_store!).returns("vs_test")
    VectorStore::IndexStatusJob.stubs(:perform_later).raises(StandardError, "queue down")

    document = nil
    assert_nothing_raised { document = @family.upload_document(file_content: "x", filename: "s.pdf") }
    assert document.persisted?
    assert_equal "processing", document.reload.status

    VectorStore::IndexStatusJob.unstub(:perform_later)
    assert_enqueued_with(job: VectorStore::IndexStatusJob) { document.poll_index_later }
  end

  test "a failed upload cleanup is recorded with its file id, and the upload still fails" do
    adapter = stub("adapter")
    error = VectorStore::UploadCleanupError.new(file_id: "file-lost",
                                                attachment_error: VectorStore::Error.new("attach failed"),
                                                cleanup_error: VectorStore::Error.new("delete failed"))
    adapter.stubs(:upload_file).returns(VectorStore::Response.new(success?: false, data: nil, error:))
    adapter.expects(:remove_file).never
    @family.stubs(:vector_store_adapter).returns(adapter)
    @family.stubs(:ensure_vector_store!).returns("vs_test")

    assert_nil @family.upload_document(file_content: "x", filename: "s.pdf")

    document = @family.family_documents.unattached.sole
    assert_equal "error", document.status
    assert_equal "file-lost", document.provider_file_id
    assert_equal "VectorStore::Error", document.metadata["cleanup_error"]
    assert_not @family.family_documents.search_copies.exists?(document.id)
  end

  test "a document row that can't be saved removes its file, and an unsuccessful removal is logged" do
    adapter = stub("adapter")
    adapter.stubs(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-1", status: "bogus" }, error: nil))
    adapter.expects(:remove_file).with(store_id: "vs_test", file_id: "file-1")
           .returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("nope")))
    @family.stubs(:vector_store_adapter).returns(adapter)
    @family.stubs(:ensure_vector_store!).returns("vs_test")
    Rails.logger.expects(:warn).with(regexp_matches(/couldn't remove unrecorded file file-1/))

    assert_raises(ActiveRecord::RecordInvalid) { @family.upload_document(file_content: "x", filename: "s.pdf") }
  end

  test "a pending row whose result can't be saved removes the uploaded file" do
    document = @family.family_documents.create!(filename: "notes.txt", status: "pending")
    adapter = stub("adapter")
    adapter.stubs(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-1", status: "bogus" }, error: nil))
    adapter.expects(:remove_file).with(store_id: "vs_test", file_id: "file-1")
           .returns(VectorStore::Response.new(success?: true, data: nil, error: nil))
    @family.stubs(:vector_store_adapter).returns(adapter)
    @family.stubs(:ensure_vector_store!).returns("vs_test")

    assert_raises(ActiveRecord::RecordInvalid) { @family.index_document(document, file_content: "x") }
    assert_nil document.reload.provider_file_id
  end

  test "deleting a family removes an OpenAI store with the backend that created it" do
    family = Family.create!(name: "Leaving", vector_store_id: "vs-openai")
    family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-1", status: "ready",
                                    metadata: { "vector_store" => "openai" })
    openai = mock("openai_adapter")
    openai.expects(:delete_store).with(store_id: "vs-openai")
          .returns(VectorStore::Response.new(success?: true, data: nil, error: nil))
    VectorStore::Openai.stubs(:for_store).returns(openai)
    configured = mock("configured_adapter")
    configured.expects(:delete_store).never
    VectorStore::Registry.stubs(:adapter).returns(configured)

    family.destroy!
  end

  test "deleting a family also deletes files that never attached to its store" do
    family = Family.create!(name: "Leaving", vector_store_id: "vs-openai", vector_store_endpoint: "https://api.openai.com/v1")
    family.family_documents.create!(filename: "lost.pdf", provider_file_id: "file-lost", status: "error",
                                    metadata: { "vector_store" => "openai", "cleanup_error" => "VectorStore::Error" })
    ok = VectorStore::Response.new(success?: true, data: nil, error: nil)
    openai = mock("openai_adapter")
    openai.expects(:remove_file).with(store_id: "vs-openai", file_id: "file-lost").returns(ok)
    openai.expects(:delete_store).with(store_id: "vs-openai").returns(ok)
    VectorStore::Openai.expects(:for_store).with("https://api.openai.com/v1", family: nil).returns(openai)

    family.destroy!
  end

  test "a new store records the server it was created on" do
    adapter = VectorStore::Openai.new(endpoint: Ai::Config::Endpoint.new(name: "openai", protocol: :compatible,
                                                                          base_url: "https://vs.example.test/v1", api_key: "k"))
    adapter.stubs(:create_store).returns(VectorStore::Response.new(success?: true, data: { id: "vs-new" }, error: nil))
    @family.update!(vector_store_id: nil)
    @family.stubs(:vector_store_adapter).returns(adapter)

    assert_equal "vs-new", @family.ensure_vector_store!
    assert_equal "https://vs.example.test/v1", @family.reload.vector_store_endpoint
  end

  test "a changed embedding model or key starts a new store, and the older copies stay unsearched" do
    @family.family_documents.delete_all
    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/nomic-embed-text")
    @family.update!(vector_store_id: "vs-old", vector_store_identity: "pgvector:embed/nomic-embed-text")
    older = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-1", status: "ready",
                                             metadata: { "vector_store" => "pgvector", "store_id" => "vs-old", "indexed_with" => "pgvector:embed/nomic-embed-text" })
    assert @family.current_vector_store?
    assert_empty @family.older_documents

    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/granite+0123456789ab")
    VectorStore::Registry.stubs(:adapter).returns(mock("store").tap { _1.expects(:search).never })

    assert_not @family.current_vector_store?
    assert_empty @family.search_documents("rent")
    assert_equal [ older ], @family.older_documents.to_a

    adapter = mock("new_store")
    adapter.expects(:create_store).returns(VectorStore::Response.new(success?: true, data: { id: "vs-new" }, error: nil))
    @family.stubs(:vector_store_adapter).returns(adapter)
    assert_equal "vs-new", @family.ensure_vector_store!
    assert_equal "pgvector:embed/granite+0123456789ab", @family.reload.vector_store_identity
    assert_equal "vs-old", @family.document_store_id(older), "the older copy keeps its own store"
  end

  test "a store from before stores recorded their model is labelled with the one in use, on the same backend" do
    use_ai_routes(vector_store_backend: :pgvector)
    VectorStore::Pgvector.stubs(:available?).returns(true)
    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/nomic-embed-text")
    document = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-1", status: "ready",
                                                metadata: { "vector_store" => "pgvector" })

    assert @family.current_vector_store?
    assert_equal "pgvector:embed/nomic-embed-text", document.reload.metadata["indexed_with"]
    assert_equal "vs_test", document.metadata["store_id"]
  end

  test "an unlabelled store on another backend is an older one" do
    @family.family_documents.delete_all
    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/nomic-embed-text")
    @family.update!(vector_store_endpoint: "https://a.example.test/v1")
    document = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-1", status: "ready",
                                                metadata: { "vector_store" => "openai" })

    assert_not @family.current_vector_store?
    assert_equal [ document ], @family.older_documents.to_a
    assert_equal "https://a.example.test/v1", document.reload.metadata["endpoint_url"]
  end

  test "an unlabelled OpenAI store on another server than the one in use now is an older one" do
    @family.family_documents.delete_all
    use_ai_routes(vector_store_backend: :openai)
    Ai::Embeddings.stubs(:identity).returns("openai:b/text-embedding-3-small")
    @family.update!(vector_store_endpoint: "https://a.example.test/v1")
    @family.stubs(:vector_store_adapter).returns(VectorStore::Openai.new(endpoint: ai_endpoint(name: "b", base_url: "https://b.example.test/v1", api_key: "k")))

    assert_not @family.current_vector_store?
    assert_equal "older:openai", @family.reload.vector_store_identity
  end

  test "an unlabelled OpenAI store on the server in use now stays current" do
    use_ai_routes(vector_store_backend: :openai)
    Ai::Embeddings.stubs(:identity).returns("openai:a/text-embedding-3-small")
    @family.update!(vector_store_endpoint: "https://a.example.test/v1")
    @family.stubs(:vector_store_adapter).returns(VectorStore::Openai.new(endpoint: ai_endpoint(name: "a", base_url: "https://a.example.test/v1", api_key: "k")))

    assert @family.current_vector_store?
  end

  test "a store on the family's own key is reached only with that key" do
    url = Ai::Transport::Http.openai_base(Ai::Config.current.endpoint("openai"))
    assert_nil VectorStore::Openai.for_store(url, family: @family), "no family key, no store"

    @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key")
    VectorStore::Openai.expects(:new).with { |endpoint:| endpoint.api_key == "family-key" }.returns(:family_store)
    assert_equal :family_store, VectorStore::Openai.for_store(url, family: @family)
  end

  test "deleting a family deletes an empty store made on its own key with that key" do
    Ai::Embeddings.stubs(:identity).returns("openai:openai/text-embedding-3-small+0123456789ab")
    family = Family.create!(name: "Leaving", vector_store_id: "vs-own", vector_store_endpoint: "https://api.openai.com/v1",
                            vector_store_identity: "openai:openai/text-embedding-3-small+0123456789ab")
    own_store = mock("own_store")
    own_store.expects(:delete_store).with(store_id: "vs-own").returns(ok)
    VectorStore.stubs(:adapter).with(family:).returns(own_store)

    family.destroy!
  end

  test "re-indexing makes and records the new copy before deleting the older one" do
    older = older_copy
    current = mock("current_store")
    current.expects(:upload_file).with(has_entries(store_id: "vs_test", file_content: "rent", filename: "lease.pdf"))
           .returns(VectorStore::Response.new(success?: true, data: { file_id: "file-new", status: "ready" }, error: nil))
    @family.stubs(:vector_store_adapter).returns(current)
    previous = mock("older_store")
    previous.expects(:remove_file).with(store_id: "vs-old", file_id: "file-old").returns(ok)
    previous.expects(:delete_store).with(store_id: "vs-old").returns(ok)
    @family.stubs(:document_adapter).returns(previous)

    assert_equal :reindexed, @family.reindex_document(older)

    older.reload
    assert_equal "file-new", older.provider_file_id
    assert_equal [ "vs_test", "pgvector:embed/nomic-embed-text" ], older.metadata.values_at("store_id", "indexed_with")
    assert_empty @family.older_documents
  end

  test "an older file its store won't delete is kept on a row of its own, for Delete older copies to retry" do
    older = older_copy
    current = mock("current_store")
    current.expects(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-new", status: "ready" }, error: nil))
    @family.stubs(:vector_store_adapter).returns(current)
    previous = mock("older_store")
    previous.expects(:remove_file).with(store_id: "vs-old", file_id: "file-old")
            .returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("down")))
    previous.expects(:delete_store).never
    @family.stubs(:document_adapter).returns(previous)

    assert_equal :reindexed, @family.reindex_document(older)

    leftover = @family.older_documents.sole
    assert_equal [ "file-old", "error", "vs-old" ], [ leftover.provider_file_id, leftover.status, leftover.metadata["store_id"] ]
    assert_equal older.id, leftover.metadata["older_copy_of"]
    assert_equal "file-new", older.reload.provider_file_id
  end

  test "a store that indexes in the background keeps the older file until the new copy is found" do
    older, previous = reindex_in_background
    assert_empty @family.older_documents, "nothing to offer while it's indexed"

    previous.expects(:remove_file).with(store_id: "vs-old", file_id: "file-old").returns(ok)
    previous.expects(:delete_store).with(store_id: "vs-old").returns(ok)
    older.update!(status: "ready")
    @family.settle_older_copy(older)

    assert_equal "file-new", older.reload.provider_file_id
    assert_equal [ older ], @family.family_documents.where(filename: "lease.pdf").to_a
  end

  test "an older copy comes back when its new one couldn't be indexed" do
    older, previous = reindex_in_background

    previous.expects(:remove_file).with(store_id: "vs_test", file_id: "file-new").returns(ok)
    older.mark_error!("indexing failed")
    @family.settle_older_copy(older)

    assert_equal [ "file-old", "ready", "vs-old" ], older.reload.then { [ _1.provider_file_id, _1.status, _1.metadata["store_id"] ] }
    assert_equal [ older ], @family.older_documents.to_a
  end

  test "after going back to an earlier model, its earlier copies can be re-indexed" do
    older = older_copy
    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/granite")

    assert_equal [ older ], @family.older_documents.to_a
  end

  test "a failed re-index leaves the older copy as it was" do
    older = older_copy
    current = mock("current_store")
    current.expects(:upload_file).returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("down")))
    @family.stubs(:vector_store_adapter).returns(current)
    @family.stubs(:document_adapter).returns(mock("older_store").tap { _1.expects(:remove_file).never })

    assert_equal :failed, @family.reindex_document(older)
    assert_equal [ older ], @family.older_documents.to_a
  end

  test "an unreadable older copy is settled as unreadable here, with its old file deleted" do
    older = older_copy.tap { _1.update!(status: "unreadable") }
    unreadable_store
    previous = mock("older_store")
    previous.expects(:remove_file).with(store_id: "vs-old", file_id: "file-old").returns(ok)
    previous.expects(:delete_store).returns(ok)
    @family.stubs(:document_adapter).returns(previous)

    assert_equal :unreadable, @family.reindex_document(older)

    assert_equal [ "unreadable", nil ], older.reload.then { [ _1.status, _1.provider_file_id ] }
    assert_empty @family.older_documents
  end

  test "a searchable older copy that can't be read here stays as it was" do
    older = older_copy
    unreadable_store
    @family.stubs(:document_adapter).returns(mock("older_store").tap { _1.expects(:remove_file).never })

    assert_equal :failed, @family.reindex_document(older)
    assert_equal [ "file-old", "ready" ], older.reload.then { [ _1.provider_file_id, _1.status ] }
  end

  test "an unreadable record with no file is tried again in a new store, and can be deleted" do
    older = older_copy(file_id: nil).tap { _1.update!(status: "unreadable") }
    assert_equal [ older ], @family.older_documents.to_a
    store = mock("current_store")
    store.expects(:remove_file).never
    store.expects(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-new", status: "processing" }, error: nil))
    @family.stubs(:vector_store_adapter).returns(store)

    assert_equal :reindexed, @family.reindex_document(older)
    older.update!(status: "ready")
    @family.settle_older_copy(older)
    assert_equal [ older ], @family.family_documents.where(filename: "lease.pdf").to_a

    older.update!(status: "unreadable", provider_file_id: nil, metadata: older.metadata.merge("indexed_with" => "pgvector:embed/granite"))
    assert @family.delete_older_document(older)
    assert_not FamilyDocument.exists?(older.id)
  end

  test "a copy the new store can't read either replaces the unreadable older one" do
    older, previous = reindex_in_background(status: "unreadable")
    previous.expects(:remove_file).with(store_id: "vs-old", file_id: "file-old").returns(ok)
    previous.expects(:delete_store).returns(ok)
    older.update!(status: "unreadable")

    @family.settle_older_copy(older)

    assert_equal "file-new", older.reload.provider_file_id
    assert_empty @family.older_documents
  end

  test "a failed re-index is remembered until the next one starts, for the model it used" do
    older = older_copy
    error = VectorStore::Error.new("down").tap { _1.original = Ai::Error::Timeout.new("slow") }
    @family.stubs(:vector_store_adapter).returns(stub(upload_file: VectorStore::Response.new(success?: false, data: nil, error:)))
    @family.reindex_document(older)
    assert_equal "Timeout", @family.indexing_failure["error"]

    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/granite")
    assert_nil @family.indexing_failure, "another model's failure"

    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/nomic-embed-text")
    assert_enqueued_with(job: OlderDocumentsJob, args: [ @family, "reindex" ]) { @family.reindex_documents_later }
    assert_nil @family.indexing_failure
  end

  test "a document whose file wasn't kept can't be re-indexed" do
    older = older_copy
    older.file.purge

    assert_equal :not_kept, @family.reindex_document(older)
    assert_nil @family.kept_file(older)
  end

  test "deleting an older copy removes it from its store, and a copy on a server that's gone just goes" do
    first = older_copy
    second = older_copy(file_id: "file-gone")
    previous = mock("older_store")
    previous.expects(:remove_file).with(store_id: "vs-old", file_id: "file-old").returns(ok)
    @family.stubs(:document_adapter).with(first).returns(previous)
    @family.stubs(:document_adapter).with(second).returns(nil)

    assert @family.delete_older_document(first)
    assert @family.delete_older_document(second)
    assert_empty @family.older_documents
    assert DebugLogEntry.where(message: "Couldn't delete an older document copy").exists?
  end

  test "a document is removed through the backend that accepted it, not the configured one" do
    document = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-1", status: "ready",
                                                metadata: { "vector_store" => "openai" })
    VectorStore::Registry.stubs(:adapter).returns(mock("pgvector").tap { _1.expects(:remove_file).never })
    openai = mock("openai_adapter")
    openai.expects(:remove_file).with(store_id: "vs_test", file_id: "file-1")
          .returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("down")))
    VectorStore::Openai.stubs(:for_store).returns(openai)

    assert_not @family.remove_document(document)
    assert document.reload.persisted?, "the row keeps the file id until the original server deletes it"
  end

  test "two jobs that start a store at once keep one, and the other is deleted" do
    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/granite")
    @family.update!(vector_store_id: "vs-old", vector_store_identity: "pgvector:embed/nomic-embed-text")
    adapter = mock("adapter")
    adapter.expects(:create_store).with do
      Family.find(@family.id).update!(vector_store_id: "vs-winner", vector_store_identity: "pgvector:embed/granite")
    end.returns(VectorStore::Response.new(success?: true, data: { id: "vs-loser" }, error: nil))
    adapter.expects(:delete_store).with(store_id: "vs-loser").returns(ok)
    @family.stubs(:vector_store_adapter).returns(adapter)

    assert_equal "vs-winner", @family.ensure_vector_store!
    assert_equal "vs-winner", @family.reload.vector_store_id
  end

  test "a re-index whose file the store can neither attach nor delete keeps its id" do
    older = older_copy
    error = VectorStore::UploadCleanupError.new(file_id: "file-lost", attachment_error: VectorStore::Error.new("attach failed"),
                                                cleanup_error: VectorStore::Error.new("delete failed"))
    @family.stubs(:vector_store_adapter).returns(stub(upload_file: VectorStore::Response.new(success?: false, data: nil, error:)))

    assert_equal :failed, @family.reindex_document(older)

    lost = @family.family_documents.find_by!(provider_file_id: "file-lost")
    assert_equal [ "vs_test", "VectorStore::Error" ], lost.metadata.values_at("store_id", "cleanup_error")
    assert_equal "file-old", older.reload.provider_file_id
  end

  test "a new copy that can't be saved leaves the older one as it was, and is removed from the store" do
    older = older_copy
    current = mock("current_store")
    current.expects(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-new", status: "processing" }, error: nil))
    current.expects(:remove_file).with(store_id: "vs_test", file_id: "file-new").returns(ok)
    @family.stubs(:vector_store_adapter).returns(current)
    older.stubs(:update!).with { |attributes| attributes[:provider_file_id] == "file-new" }.raises(ActiveRecord::StatementInvalid, "gone")

    assert_raises(ActiveRecord::StatementInvalid) { @family.reindex_document(older) }

    assert_equal [ older ], @family.family_documents.where(filename: "lease.pdf").to_a
    assert_equal "file-old", older.reload.provider_file_id
  end

  test "a failed new copy its store won't delete is kept on a row of its own" do
    older, previous = reindex_in_background
    previous.expects(:remove_file).with(store_id: "vs_test", file_id: "file-new")
            .returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("down")))
    older.mark_error!("indexing failed")

    @family.settle_older_copy(older)

    assert_equal "file-old", older.reload.provider_file_id
    assert_equal "vs_test", @family.family_documents.find_by!(provider_file_id: "file-new").metadata["store_id"]
  end

  test "an unlabelled OpenAI store was made with the server's key, so the family's own makes it an older one" do
    use_ai_routes(vector_store_backend: :openai)
    Ai::Embeddings.stubs(:identity).returns("openai:a/text-embedding-3-small")
    Ai::Embeddings.stubs(:family_key?).returns(true)
    @family.update!(vector_store_endpoint: "https://a.example.test/v1")
    @family.stubs(:vector_store_adapter).returns(VectorStore::Openai.new(endpoint: ai_endpoint(name: "a", base_url: "https://a.example.test/v1", api_key: "k")))

    assert_not @family.current_vector_store?
  end

  test "an unlabelled store with no recorded server keeps the one it's on now" do
    use_ai_routes(vector_store_backend: :openai)
    Ai::Embeddings.stubs(:identity).returns("openai:a/text-embedding-3-small")
    store = VectorStore::Openai.new(endpoint: ai_endpoint(name: "a", base_url: "https://a.example.test/v1", api_key: "k"))
    VectorStore.stubs(:adapter_for).returns(store)
    @family.stubs(:vector_store_adapter).returns(store)
    @family.update!(vector_store_endpoint: nil)
    document = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-1", status: "ready", metadata: { "vector_store" => "openai" })

    @family.current_vector_store?

    assert_equal "https://a.example.test/v1", @family.reload.vector_store_endpoint
    assert_equal "https://a.example.test/v1", document.reload.metadata["endpoint_url"]
  end

  private
    def ok = VectorStore::Response.new(success?: true, data: nil, error: nil)

    # A copy made with an earlier model, its file kept, while the store in use is pgvector's nomic one.
    def reindex_in_background(status: "ready")
      older = older_copy.tap { _1.update!(status:) }
      current = mock("current_store")
      current.expects(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-new", status: "processing" }, error: nil))
      @family.stubs(:vector_store_adapter).returns(current)
      previous = mock("older_store")
      @family.stubs(:document_adapter).returns(previous)
      assert_equal :reindexed, @family.reindex_document(older)
      [ older, previous ]
    end

    def unreadable_store
      response = VectorStore::Response.new(success?: false, data: nil, error: VectorStore::UnreadableError.new("no text"))
      @family.stubs(:vector_store_adapter).returns(stub(upload_file: response))
    end

    def older_copy(file_id: "file-old")
      @family.family_documents.where(provider_file_id: [ nil, "file-abc123", "file-def456" ]).delete_all
      Ai::Embeddings.stubs(:identity).returns("pgvector:embed/nomic-embed-text")
      @family.update!(vector_store_identity: "pgvector:embed/nomic-embed-text")
      document = @family.family_documents.create!(filename: "lease.pdf", provider_file_id: file_id, status: "ready",
                                                   metadata: { "vector_store" => "pgvector", "store_id" => "vs-old", "indexed_with" => "pgvector:embed/granite" })
      document.file.attach(io: StringIO.new("rent"), filename: "lease.pdf")
      document
    end
end
