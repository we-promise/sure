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
    assert_enqueued_with(job: IndexFamilyDocumentJob) { document = @family.upload_document_later(file) }

    assert document.persisted?
    assert_equal "notes.txt", document.filename
    assert_equal "pending", document.status
    assert document.file.attached?
    assert_equal "a note", document.file.download
  end

  test "upload_document_later keeps the bytes when the queue raises, and recovery retries the upload" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    IndexFamilyDocumentJob.expects(:perform_later).raises(Redis::CannotConnectError)

    assert_equal false, @family.upload_document_later(file)

    document = @family.family_documents.find_by!(filename: "notes.txt")
    assert_equal "error", document.status
    assert_equal "Redis::CannotConnectError", document.metadata["enqueue_error"]
    assert_equal "a note", document.file.download

    IndexFamilyDocumentJob.expects(:perform_later).with { |arg| arg.id == document.id }
    FamilyDocument.requeue_index_polls
    assert_equal "pending", document.reload.status
    # The marker stays until the job runs: after-commit enqueueing means a rejected retry must
    # still be selectable by the next recovery pass.
    assert_equal "Redis::CannotConnectError", document.metadata["enqueue_error"]
    assert_equal "a note", document.file.download
  end

  test "recovery keeps the marker and the bytes when the retry enqueue fails" do
    document = @family.family_documents.create!(filename: "notes.txt", status: "error",
      metadata: { "enqueue_error" => "Redis::CannotConnectError", "error" => "indexing job enqueue failed" })
    document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")

    # The retry is enqueued after the recovery transaction commits, so the queue can reject it
    # while the row is already pending.
    IndexFamilyDocumentJob.expects(:perform_later).raises(Redis::CannotConnectError)
    assert_nothing_raised { FamilyDocument.requeue_index_polls }

    assert_equal "pending", document.reload.status
    assert_equal "Redis::CannotConnectError", document.metadata["enqueue_error"]
    assert_equal "a note", document.file.download
  end

  test "an enqueue that raises after the job already indexed the upload keeps its result" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    IndexFamilyDocumentJob.expects(:perform_later).with do |document|
      document.update!(status: "ready", provider_file_id: "file-1")
      true
    end.raises(Redis::CannotConnectError)

    document = @family.upload_document_later(file)

    assert_equal "ready", document.reload.status
    assert_nil document.metadata["enqueue_error"]
  end

  test "an upload whose job was lost is sent again by recovery and settles with one provider file" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    document = @family.upload_document_later(file)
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

  test "a recovery enqueue that raises is logged and the sweep goes on" do
    first, second = 2.times.map do |i|
      @family.family_documents.create!(filename: "n#{i}.txt", status: "error",
        metadata: { "enqueue_error" => "Redis::CannotConnectError" })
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
  end

  test "upload_document_later fails and purges the staged file when the queue rejects the job" do
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "a note")
    IndexFamilyDocumentJob.expects(:perform_later).returns(false)

    result = @family.upload_document_later(file)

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
    adapter.stubs(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-1" }, error: nil))
    adapter.expects(:remove_file).with(store_id: "vs_test", file_id: "file-1")
           .returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("nope")))
    @family.stubs(:vector_store_adapter).returns(adapter)
    @family.stubs(:ensure_vector_store!).returns("vs_test")
    @family.family_documents.stubs(:create!).raises(ActiveRecord::RecordInvalid)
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
    VectorStore::Openai.expects(:for_store).with("https://api.openai.com/v1").returns(openai)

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

  test "an existing OpenAI store stays on the server that created it when the embed route moves" do
    @family.update!(vector_store_endpoint: "https://a.example.test/v1")
    VectorStore::Registry.stubs(:adapter).returns(VectorStore::Openai.new(endpoint: ai_endpoint(name: "b", base_url: "https://b.example.test/v1", api_key: "k")))
    original = mock("server_a")
    original.expects(:search).returns(VectorStore::Response.new(success?: true, data: [], error: nil))
    VectorStore::Openai.expects(:for_store).with("https://a.example.test/v1").returns(original)

    @family.search_documents("rent")
  end

  test "an OpenAI store stays on OpenAI for search and upload after the backend switches to pgvector" do
    @family.update!(vector_store_endpoint: "https://a.example.test/v1")
    VectorStore::Registry.stubs(:adapter).returns(mock("pgvector").tap { _1.expects(:search).never; _1.expects(:upload_file).never })
    original = mock("server_a")
    original.expects(:search).returns(VectorStore::Response.new(success?: true, data: [], error: nil))
    original.expects(:upload_file).with(has_entry(store_id: "vs_test"))
            .returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("down")))
    VectorStore::Openai.stubs(:for_store).with("https://a.example.test/v1").returns(original)

    @family.search_documents("rent")
    assert_nil @family.upload_document(file_content: "x", filename: "a.pdf")
  end

  test "a store from before its server was recorded is pinned to the one that reaches it" do
    configured = VectorStore::Openai.new(endpoint: ai_endpoint(name: "openai", base_url: "https://vs.example.test/v1", api_key: "k"))
    configured.stubs(:search).returns(VectorStore::Response.new(success?: true, data: [], error: nil))
    VectorStore::Registry.stubs(:adapter).returns(configured)
    VectorStore::Openai.stubs(:for_store).with(nil).returns(configured)

    @family.search_documents("rent")

    assert_equal "https://vs.example.test/v1", @family.reload.vector_store_endpoint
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
end
