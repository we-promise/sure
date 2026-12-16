require "test_helper"

class OlderDocumentsJobTest < ActiveJob::TestCase
  setup do
    @family = families(:dylan_family)
    @family.family_documents.delete_all
    @older = @family.family_documents.create!(filename: "lease.pdf", provider_file_id: "file-old", status: "ready",
                                              metadata: { "store_id" => "vs-old", "indexed_with" => "pgvector:embed/granite" })
    @unattached = @family.family_documents.create!(filename: "lost.pdf", provider_file_id: "file-lost", status: "error",
                                                   metadata: { "store_id" => "vs-old", "indexed_with" => "pgvector:embed/granite", "cleanup_error" => "VectorStore::Error" })
    Ai::Embeddings.stubs(:identity).returns("pgvector:embed/nomic-embed-text")
    @family.update!(vector_store_id: "vs-new", vector_store_identity: "pgvector:embed/nomic-embed-text")
  end

  test "re-indexing moves search copies, deletes files never attached, then indexes stored statements" do
    Family.any_instance.expects(:reindex_document).with(@older).returns(:reindexed)
    Family.any_instance.expects(:delete_older_document).with(@unattached).returns(true)

    assert_enqueued_with(job: IndexStoredStatementsJob) { OlderDocumentsJob.perform_now(@family, "reindex") }
  end

  test "re-indexing waits for Documents to be available" do
    @family.stubs(:embedding_allowed?).returns(false)
    Family.any_instance.expects(:reindex_document).never

    OlderDocumentsJob.perform_now(@family, "reindex")
  end

  test "deleting removes every older copy, and a failure is logged without stopping the rest" do
    Family.any_instance.expects(:delete_older_document).with(@older).raises(VectorStore::Error, "down")
    Family.any_instance.expects(:delete_older_document).with(@unattached).returns(true)

    assert_difference -> { DebugLogEntry.count }, 1 do
      OlderDocumentsJob.perform_now(@family, "delete")
    end
  end

  test "a copy another job is moving is skipped, and a lost job's claim is taken over" do
    @unattached.destroy!
    @older.update!(metadata: @older.metadata.merge("moving_since" => 5.minutes.ago.iso8601))
    Family.any_instance.expects(:reindex_document).never
    OlderDocumentsJob.perform_now(@family, "reindex")

    @older.update!(metadata: @older.metadata.merge("moving_since" => 2.hours.ago.iso8601))
    Family.any_instance.unstub(:reindex_document)
    Family.any_instance.expects(:reindex_document).with { |document| document.metadata.key?("moving_since") }.returns(:failed)
    OlderDocumentsJob.perform_now(@family, "reindex")

    assert_not @older.reload.metadata.key?("moving_since"), "a failed move releases its claim"
  end
end
