require "test_helper"

# A household that doesn't keep statement files drops each one once nothing needs it; the statement,
# its reading and its search copy stay. Keeping is the default, and turning it off drops nothing stored.
class AccountStatement::FileRetentionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    AccountStatement.any_instance.stubs(:index_in_vector_store_later)
    @statement = AccountStatement.create_from_upload!(family: @family, account: accounts(:depository),
                                                      file: uploaded_file(filename: "jan.csv", content_type: "text/csv"))
  end

  test "a kept file stays, and turning keeping off drops nothing already stored" do
    copy!("ready")
    assert_not @statement.purge_original_file_if_settled

    @family.update!(ai_keep_statement_files: false)
    assert @statement.reload.original_file.attached?
  end

  test "a file stored while files were kept stays, also when its statement is indexed or imported again" do
    travel 1.minute
    @family.update!(ai_keep_statement_files: false)
    copy!("ready")

    assert_no_enqueued_jobs(only: PurgeStatementFileJob) { @statement.reload.purge_original_file_later }
    assert_not @statement.purge_original_file_if_settled
  end

  test "uploading a statement again after its file was dropped gives it the file back" do
    dropping!
    copy!("ready")
    @statement.purge_original_file_if_settled
    assert_not @statement.reload.original_file.attached?

    error = assert_raises(AccountStatement::DuplicateUploadError) do
      AccountStatement.create_from_upload!(family: @family, account: accounts(:depository), file: uploaded_file(filename: "jan.csv", content_type: "text/csv"))
    end

    assert_equal @statement, error.statement
    assert @statement.reload.original_file.attached?
    assert_not @statement.original_file_purged?
  end

  test "a queue that's down doesn't fail the copy that was just indexed" do
    dropping!
    PurgeStatementFileJob.stubs(:perform_later).raises(RedisClient::CannotConnectError, "down")
    copy = copy!("processing")

    assert_nothing_raised { copy.update!(status: "ready") }
    assert DebugLogEntry.exists?(source: "AccountStatement#purge_original_file_later")
  end

  test "the file goes once its search copy is ready, and the statement stays valid" do
    dropping!
    copy = copy!("processing")
    assert_not @statement.purge_original_file_if_settled, "not while the copy is still being indexed"

    assert_enqueued_with(job: PurgeStatementFileJob, args: [ @statement ]) { copy.update!(status: "ready") }
    assert @statement.purge_original_file_if_settled

    @statement.reload
    assert_not @statement.original_file.attached?
    assert @statement.original_file_purged?
    assert @statement.valid?
    assert_nil @family.kept_file(copy), "nothing to re-index from"
  end

  test "an import that isn't final keeps the file, and completing it is the next chance to drop it" do
    dropping!
    copy!("ready")
    import = PdfImport.new(family: @family, account_statement: @statement, status: :pending)
    import.save!(validate: false)

    assert_not @statement.purge_original_file_if_settled

    assert_enqueued_with(job: PurgeStatementFileJob) { import.update_attribute(:status, "complete") }
    assert @statement.reload.purge_original_file_if_settled
    assert_not import.reload.rereadable?, "no file to read again"
  end

  private
    # The household had stopped keeping files before this statement came in.
    def dropping!
      travel_to(1.day.ago) { @family.update!(ai_keep_statement_files: false) }
      @statement.family.reload
    end

    def copy!(status)
      @family.family_documents.create!(filename: "jan.csv", provider_file_id: "file-jan", status:,
                                       metadata: { "account_statement_id" => @statement.id })
    end
end
