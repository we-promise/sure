require "test_helper"

# Waiting for an OpenAI vector store to index a document.
class VectorStore::IndexStatusJobTest < ActiveJob::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(vector_store_id: "vs_abc123")
    @adapter = mock("vector_store_adapter")
    VectorStore::Registry.stubs(:adapter).returns(@adapter)
    @document = @family.family_documents.create!(filename: "bac.pdf", provider_file_id: "file-xyz", status: "pending")
    @document.update_column(:status, "processing")
  end

  test "an empty index is unreadable, not ready" do
    expect_status("unreadable")

    VectorStore::IndexStatusJob.perform_now(@document)

    assert_equal "unreadable", @document.reload.status
  end

  test "a settled document purges its upload after the status write commits" do
    @document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")
    expect_status("ready")
    @document.file.expects(:purge).with do
      assert_equal "ready", @document.reload.status
      true
    end

    VectorStore::IndexStatusJob.perform_now(@document)
  end

  test "a household keeping uploaded documents keeps the file, to re-index it later" do
    @family.update!(ai_keep_document_files: true)
    @document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")
    expect_status("ready")

    VectorStore::IndexStatusJob.perform_now(@document)

    assert_equal "ready", @document.reload.status
    assert @document.file.attached?
  end

  test "a failed purge queues a retry without repeating indexing or changing the status" do
    @document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")
    expect_status("ready")
    @document.stubs(:purge_file_if_settled).raises(StandardError, "storage down")

    assert_enqueued_with(job: VectorStore::PurgeDocumentFileJob) do
      VectorStore::IndexStatusJob.perform_now(@document)
    end

    assert_equal "ready", @document.reload.status
    assert @document.file.attached?
  end

  test "a failed service delete keeps the attachment so the purge retry can remove the bytes" do
    @document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")
    expect_status("ready")
    service = @document.file.blob.service
    service.stubs(:delete).raises(IOError, "disk down")

    assert_enqueued_with(job: VectorStore::PurgeDocumentFileJob) do
      VectorStore::IndexStatusJob.perform_now(@document)
    end

    assert_equal "ready", @document.reload.status
    assert @document.file.attached?, "Active Storage must still know the blob whose delete failed"

    service.unstub(:delete)
    VectorStore::PurgeDocumentFileJob.perform_now(@document)

    assert_not @document.reload.file.attached?
  end

  test "the purge retry job cleans up a settled upload" do
    @document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")
    @document.update!(status: "ready")

    VectorStore::PurgeDocumentFileJob.perform_now(@document)

    assert_not @document.reload.file.attached?
  end

  test "a terminal indexing error purges its upload after the error write commits" do
    @document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")
    expect_status("error", error: "bad file")
    @document.file.expects(:purge).with do
      assert_equal "error", @document.reload.status
      true
    end

    VectorStore::IndexStatusJob.perform_now(@document)
  end

  test "a poll-cap timeout is resumable while a provider error stays terminal" do
    expect_status("processing")
    VectorStore::IndexStatusJob.perform_now(@document, VectorStore::IndexStatusJob::MAX_POLLS)
    assert_equal true, @document.reload.metadata["indexing_timeout"]

    assert_enqueued_with(job: VectorStore::IndexStatusJob) { assert @document.poll_index_later }
    @document.reload
    assert_equal "processing", @document.status
    assert_nil @document.metadata["indexing_timeout"]

    @document.mark_error!("bad file")
    assert_not @document.poll_index_later
    assert_equal "error", @document.reload.status
  end

  test "a status request that fails leaves the document processing and polls again, then records the outcome" do
    @adapter.expects(:file_status).returns(VectorStore::Response.new(success?: false, data: nil, error: VectorStore::Error.new("503")))
    assert_enqueued_with(job: VectorStore::IndexStatusJob, args: [ @document, 2 ]) { VectorStore::IndexStatusJob.perform_now(@document) }
    assert_equal "processing", @document.reload.status

    expect_status("ready")
    VectorStore::IndexStatusJob.perform_now(@document, 2)
    assert_equal "ready", @document.reload.status
  end

  test "an unavailable backend that accepted the document errors instead of calling it ready" do
    @document.update_column(:metadata, { "vector_store" => "openai" })
    @adapter.expects(:file_status).never
    VectorStore::Openai.stubs(:for_store).returns(nil)

    VectorStore::IndexStatusJob.perform_now(@document)

    assert_equal "error", @document.reload.status
    assert_match(/openai/, @document.metadata["error"])
  end

  test "polls with the backend that accepted the document, not the configured one" do
    @document.update_column(:metadata, { "vector_store" => "openai" })
    openai = mock("openai_adapter")
    openai.expects(:file_status).with(store_id: "vs_abc123", file_id: "file-xyz")
          .returns(VectorStore::Response.new(success?: true, data: { status: "ready" }, error: nil))
    VectorStore::Openai.stubs(:for_store).returns(openai)
    @adapter.expects(:file_status).never

    VectorStore::IndexStatusJob.perform_now(@document)

    assert_equal "ready", @document.reload.status
  end

  # A second poll can finish the index while an older one is between its HTTP call and its write.
  test "a late error poll cannot overwrite a document already ready" do
    expect_concurrent_status("ready", "error", error: "bad file")

    VectorStore::IndexStatusJob.perform_now(@document)

    assert_equal "ready", @document.reload.status
  end

  test "a late poll-cap failure cannot overwrite a document already ready" do
    expect_concurrent_status("ready", "processing")

    VectorStore::IndexStatusJob.perform_now(@document, VectorStore::IndexStatusJob::MAX_POLLS)

    assert_equal "ready", @document.reload.status
  end

  test "a late poll says nothing about a file that replaced the one it asked about" do
    adapter = stub("vector_store_adapter")
    document = @document
    adapter.define_singleton_method(:file_status) do |**_args|
      FamilyDocument.find(document.id).update_column(:provider_file_id, "file-newer")
      VectorStore::Response.new(success?: true, data: { status: "ready" }, error: nil)
    end
    VectorStore::Registry.stubs(:adapter).returns(adapter)

    VectorStore::IndexStatusJob.perform_now(@document)

    assert_equal [ "processing", "file-newer" ], @document.reload.then { [ _1.status, _1.provider_file_id ] }
  end

  test "a retry after the result was saved still settles the older copy" do
    @document.update_column(:status, "ready")
    @document.family.expects(:settle_older_copy).with(@document)

    VectorStore::IndexStatusJob.perform_now(@document)
  end

  test "a rejected requeue leaves the document processing and recoverable" do
    expect_status("processing")
    enqueuer = stub("job_enqueuer")
    enqueuer.stubs(:perform_later).raises(StandardError, "queue down")
    VectorStore::IndexStatusJob.stubs(:set).returns(enqueuer)

    assert_nothing_raised { VectorStore::IndexStatusJob.perform_now(@document) }
    assert_equal "processing", @document.reload.status

    VectorStore::IndexStatusJob.unstub(:set)
    assert_enqueued_with(job: VectorStore::IndexStatusJob) { VectorStore::RequeueIndexPollsJob.perform_now }
  end

  private
    def expect_concurrent_status(concurrent_status, reported_status, error: nil)
      adapter = stub("vector_store_adapter")
      document = @document
      adapter.define_singleton_method(:file_status) do |**_args|
        FamilyDocument.find(document.id).update_column(:status, concurrent_status)
        VectorStore::Response.new(success?: true, data: { status: reported_status, error: }.compact, error: nil)
      end
      VectorStore::Registry.stubs(:adapter).returns(adapter)
    end

    def expect_status(status, error: nil)
      @adapter.expects(:file_status).with(store_id: "vs_abc123", file_id: "file-xyz")
              .returns(VectorStore::Response.new(success?: true, data: { status:, error: }.compact, error: nil))
    end
end
