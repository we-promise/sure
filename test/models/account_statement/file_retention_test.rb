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

  test "the file goes once its search copy is ready, and the statement stays valid" do
    @family.update!(ai_keep_statement_files: false)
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
    @family.update!(ai_keep_statement_files: false)
    copy!("ready")
    import = PdfImport.new(family: @family, account_statement: @statement, status: :pending)
    import.save!(validate: false)

    assert_not @statement.purge_original_file_if_settled

    assert_enqueued_with(job: PurgeStatementFileJob) { import.update_attribute(:status, "complete") }
    assert @statement.reload.purge_original_file_if_settled
    assert_not import.reload.rereadable?, "no file to read again"
  end

  private
    def copy!(status)
      @family.family_documents.create!(filename: "jan.csv", provider_file_id: "file-jan", status:,
                                       metadata: { "account_statement_id" => @statement.id })
    end
end
