require "test_helper"

# A vault upload is indexed while the family's Documents row is on and `embed` is routed, whoever
# uploaded it; turning Documents on indexes what's stored; the indexing job re-checks both; a search
# returns only documents the asking user may read; and search_family_files is always listed,
# falling back to the vault's metadata with the router's reason.
class AiDocumentsTest < ActiveSupport::TestCase
  ai_capsule!
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
  end

  test "a vault upload is indexed while Documents is on and embed routed, whatever the uploader's own switch" do
    [ [ true, true, true, 1 ], [ false, true, true, 1 ], [ true, false, true, 0 ], [ true, true, false, 0 ] ].each do |switch, documents, embed, expected|
      clear_enqueued_jobs
      @user.update!(ai_enabled: switch)
      documents ? @family.consent_ai!(:embed, by: nil) : @family.withdraw_ai_consent!(:embed)
      embed ? use_ai_routes : use_ai_routes(embed: [])

      statement(@family, uploader: @user).save!

      assert_equal expected, enqueued_jobs.count { _1["job_class"] == "IndexAccountStatementJob" }, "switch #{switch}, documents #{documents}, embed #{embed}"
    end
  end

  test "turning Documents on indexes each stored statement without a copy once, its uploader's switch off included" do
    use_ai_routes
    @family.withdraw_ai_consent!(:embed)
    @user.update!(ai_enabled: false)
    unindexed = statement(@family, uploader: @user).tap(&:save!)
    indexed = statement(@family).tap(&:save!)
    @family.family_documents.create!(filename: "s.pdf", status: "ready", metadata: { "account_statement_id" => indexed.id })
    clear_enqueued_jobs

    perform_enqueued_jobs(only: IndexStoredStatementsJob) { @family.turn_on_ai_features!(%i[embed], by: @user) }

    assert_equal [ [ unindexed.id ] ], enqueued_jobs.select { _1["job_class"] == "IndexAccountStatementJob" }.map { _1["arguments"] }
  end

  test "the indexing job runs on embed's lane and re-checks the route" do
    use_ai_routes(embed: [])
    record = statement(@family).tap(&:save!)
    @family.expects(:upload_document).never
    AccountStatement.any_instance.expects(:index_in_vector_store!).never

    IndexAccountStatementJob.perform_now(record.id)

    assert_equal Ai::Routes.queue_for(:embed), IndexAccountStatementJob.new.queue_name
  end

  test "a search returns only documents the asking user may read" do
    guest = users(:family_member)
    AccountStatement.stubs(:statement_manager?).with(@user).returns(true)
    AccountStatement.stubs(:statement_manager?).with(guest).returns(false)   # as a guest is
    readable = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-tax", status: "ready")
    unlinked = @family.family_documents.create!(filename: "stmt.pdf", provider_file_id: "file-stmt", status: "ready",
                                                metadata: { "account_statement_id" => SecureRandom.uuid })
    results = [ { file_id: readable.provider_file_id, content: "a" }, { file_id: unlinked.provider_file_id, content: "b" } ]

    assert_equal %w[file-tax file-stmt], @family.readable_documents(results, @user).map { _1[:file_id] }
    assert_equal %w[file-tax], @family.readable_documents(results, guest).map { _1[:file_id] }
  end

  test "search_family_files is always listed, and without AI falls back with the router's reason" do
    use_no_ai

    assert_includes Assistant.function_classes(@user), Assistant::Function::SearchFamilyFiles
    result = Assistant::Function::SearchFamilyFiles.new(@user).call("query" => "statement")
    assert_equal "metadata_only", result[:search_mode]
    assert_equal "not_configured", result[:reason]
  end

  test "a search embeds its query under search_documents, on embed's model" do
    use_ai_routes
    requests = stub_ai
    VectorStore::Pgvector.any_instance.stubs(:ensure_schema!)
    VectorStore::Pgvector.any_instance.stubs(:connection).returns(stub(exec_query: [], select_value: nil, quote_table_name: "chunks", table_exists?: true))
    VectorStore::Registry.stubs(:adapter).returns(VectorStore::Pgvector.new)
    @family.update!(vector_store_id: "store-1")

    @family.search_documents("rent", user: @user)

    assert_equal [ :search_documents ], requests.map(&:feature)
    assert_equal [ "nomic-embed-text" ], requests.map { _1.model.name }
  end

  test "a search hit with no family_documents row is withheld, with or without an asking user" do
    tracked = @family.family_documents.create!(filename: "tax.pdf", provider_file_id: "file-tax", status: "ready")
    results = [ { file_id: tracked.provider_file_id, content: "a" }, { file_id: "file-lost", content: "an untracked statement" } ]

    assert_equal %w[file-tax], @family.readable_documents(results, @user).map { _1[:file_id] }
    assert_equal %w[file-tax], @family.tracked_documents(results).map { _1[:file_id] }
  end

  test "an uploaded file whose row can't be written is removed from the store again" do
    adapter = mock("adapter")
    adapter.expects(:upload_file).returns(VectorStore::Response.new(success?: true, data: { file_id: "file-1", status: "bogus" }, error: nil))
    adapter.expects(:remove_file).with(store_id: "vs-1", file_id: "file-1")
    @family.stubs(:vector_store_adapter).returns(adapter)
    @family.stubs(:ensure_vector_store!).returns("vs-1")

    assert_raises(ActiveRecord::RecordInvalid) { @family.upload_document(file_content: "x", filename: "s.pdf") }
  end

  test "the indexing job sends nothing once the family has turned Documents off" do
    use_ai_routes
    record = statement(@family, uploader: @user).tap(&:save!)
    @family.withdraw_ai_consent!(:embed)
    AccountStatement.any_instance.expects(:index_in_vector_store!).never

    IndexAccountStatementJob.perform_now(record.id)
  end

  test "a statement with no uploader recorded, or whose uploader turned AI off, is indexed while Documents is on" do
    use_ai_routes
    @family.users.update_all(ai_enabled: false)
    record = statement(@family).tap(&:save!)
    AccountStatement.any_instance.expects(:index_in_vector_store!).returns(true).twice

    IndexAccountStatementJob.perform_now(record.id)
    IndexAccountStatementJob.perform_now(record.id, @user.id)
  end

  test "an uploaded document is marked failed and nothing is sent once the family turned Documents off" do
    use_ai_routes
    document = @family.family_documents.create!(filename: "notes.txt", status: "pending", uploader: @user)
    document.file.attach(io: StringIO.new("a note"), filename: "notes.txt", content_type: "text/plain")
    @family.withdraw_ai_consent!(:embed)
    Family.any_instance.expects(:index_document).never

    IndexFamilyDocumentJob.perform_now(document)

    assert_equal "error", document.reload.status
  end

  test "a copy already uploaded but still processing is polled again instead of uploaded twice" do
    record = statement(@family).tap(&:save!)
    copy = @family.family_documents.create!(filename: "s.pdf", provider_file_id: "file-s", status: "ready",
                                            metadata: { "account_statement_id" => record.id })
    copy.update_column(:status, "processing")
    @family.expects(:upload_document).never

    assert_enqueued_with(job: VectorStore::IndexStatusJob) { assert_not record.index_in_vector_store! }
  end

  test "the family's store goes only when its deletion commits" do
    family = Family.create!(name: "Leaving", vector_store_id: "vs-gone")
    adapter = mock("adapter")
    VectorStore::Registry.stubs(:adapter).returns(adapter)

    adapter.expects(:delete_store).never
    Family.transaction do
      family.destroy!
      raise ActiveRecord::Rollback
    end

    adapter.expects(:delete_store).with(store_id: "vs-gone").returns(VectorStore::Response.new(success?: true, data: nil, error: nil))
    family.reload.destroy!
  end

  private
    def statement(family, uploader: nil)
      family.account_statements.build(uploader:, filename: "releve-#{SecureRandom.hex(4)}.pdf", content_type: "application/pdf", byte_size: 42,
                                      checksum: SecureRandom.hex(16), content_sha256: SecureRandom.hex(32), source: :manual_upload,
                                      upload_status: :stored, review_status: :unmatched, currency: "USD").tap do
        _1.original_file.attach(io: StringIO.new("%PDF-1.4 fake"), filename: "releve.pdf", content_type: "application/pdf")
      end
    end
end
