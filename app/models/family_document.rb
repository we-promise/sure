class FamilyDocument < ApplicationRecord
  belongs_to :family
  # Optional: a tax return or a contract belongs to the family, not to one
  # account. Only a document that names an account is filtered on it.
  belongs_to :account, optional: true
  # Who uploaded it from the imports page; nil for a statement's search copy.
  belongs_to :uploader, class_name: "User", optional: true

  has_one_attached :file

  # A statement's file may go once its search copy is ready (AccountStatement#purge_original_file_if_settled).
  after_commit :purge_statement_file_later, if: -> { saved_change_to_status?(to: "ready") && metadata.to_h["account_statement_id"] }

  SUPPORTED_EXTENSIONS = VectorStore::Base::SUPPORTED_EXTENSIONS

  validates :filename, presence: true
  # unreadable: no text to index (a scan or a damaged file). provider_file_id is nil unless the store kept the file.
  STATUSES = %w[pending processing ready unreadable error].freeze
  validates :status, inclusion: { in: STATUSES }

  # readable_by trusts the account, so it has to be the document's family's.
  validate :account_belongs_to_family

  # A PDF ProcessPdfJob processed before documents recorded their statement or import.
  UNKNOWN_STATEMENT = <<~SQL.squish.freeze
    jsonb_exists(COALESCE(family_documents.metadata, '{}'::jsonb), 'type')
    AND NOT jsonb_exists_any(COALESCE(family_documents.metadata, '{}'::jsonb), array['account_statement_id', 'pdf_import_id'])
  SQL

  scope :ready, -> { where(status: "ready") }
  # Rows that only keep an uploaded file's id for cleanup: its attachment and its compensating
  # deletion both failed (Family#upload_document). They are not search copies.
  scope :unattached, -> { where.not("metadata->>'cleanup_error' IS NULL") }
  scope :search_copies, -> { where("metadata->>'cleanup_error' IS NULL") }

  # The documents a user may read, among those whose indexing succeeded (an error or unreadable
  # one has nothing usable): those on an account they can reach, and those with no account. The
  # store is family-wide, so this is the only filter between members. A statement not yet
  # matched to an account follows AccountStatement#viewable_by?: statement managers only. Other
  # documents without an account (a tax return) are the whole family's, except a PDF processed
  # before documents recorded their statement: it carries only its document type and could come
  # from any account, so nobody reads it.
  scope :readable_by, ->(user) {
    unlinked = where(account_id: nil).where.not(UNKNOWN_STATEMENT)
    unlinked = unlinked.where("metadata->>'account_statement_id' IS NULL") unless AccountStatement.statement_manager?(user)

    unlinked.or(where(account_id: Account.accessible_by(user).select(:id)))
            .where(status: "ready")
  }
  scope :failed_uploads_by, ->(user) { where(uploader: user, status: %w[error unreadable], updated_at: 7.days.ago..) }

  # Watches an asynchronous index until it settles (VectorStore::IndexStatusJob). The enqueue runs
  # after commit, so a queue failure must not fail the insert: the row and its file are already in
  # the store and can be polled again.
  after_create_commit :poll_index_later, if: -> { status == "processing" }

  # An indexing job holds its pending row this long. After it, the job is presumed lost.
  INDEXING_CLAIM_TTL = 1.hour

  # Recovery for work whose job was lost: a copy still `processing` whose poll was lost (polling
  # again is harmless), and an upload left pending with no live job, whether its enqueue raised or
  # the queue lost the job.
  def self.requeue_index_polls
    where(status: "processing").find_each(&:poll_index_later)
    where(status: "pending", updated_at: ...INDEXING_CLAIM_TTL.ago).find_each(&:index_again_later)
  end

  # Sends a kept upload to IndexFamilyDocumentJob again. The enqueue runs after the row lock is
  # released, so a queue error lands here and the sweep goes on to the next row.
  def index_again_later
    resend = with_lock { status == "pending" && !indexing_claimed? && updated_at < INDEXING_CLAIM_TTL.ago }
    IndexFamilyDocumentJob.perform_later(self) if resend
  rescue StandardError => e
    DebugLogEntry.capture(
      category: "documents",
      level: "warn",
      message: "Couldn't queue a recovery index job for an uploaded document: #{e.class}",
      source: "FamilyDocument#index_again_later",
      family: family,
      metadata: { family_document_id: id }
    )
  end

  # Takes the pending row for one indexing job, so two deliveries never upload it twice. Returns
  # false when the row is settled or another job's claim is still live.
  def claim_for_indexing!
    with_lock do
      next false unless status == "pending" && !indexing_claimed?

      update!(metadata: metadata.to_h.merge("indexing_since" => Time.current.iso8601))
      true
    end
  end

  # Takes an older copy for one re-index or delete (OlderDocumentsJob) while the block, run under
  # the row lock, still holds; the upload then runs outside the lock, and a second job skips the
  # row. A claim older than INDEXING_CLAIM_TTL is a lost job's, and is taken over.
  def claim_for_moving!
    with_lock do
      since = metadata.to_h["moving_since"]
      next false if since.present? && Time.iso8601(since) > INDEXING_CLAIM_TTL.ago
      next false unless yield

      @moving_claim = Time.current.iso8601(6)
      update!(metadata: metadata.to_h.merge("moving_since" => @moving_claim))
      true
    end
  end

  # Only this job's claim, on the row as it is now: another job can have taken an expired one over
  # and recorded a new copy.
  def release_moving_claim!
    self.class.find_by(id:)&.then do |row|
      row.with_lock { row.update!(metadata: row.metadata.except("moving_since")) if row.metadata.to_h["moving_since"] == @moving_claim }
    end
  end

  def indexing_claimed?
    since = metadata.to_h["indexing_since"]
    since.present? && Time.iso8601(since) > INDEXING_CLAIM_TTL.ago
  end

  def poll_index_later
    # A reread of the same document resumes a copy whose poll cap was reached while the provider
    # was still indexing. Other errors stay terminal: they need a new upload/copy, not another poll.
    if status == "error" && metadata.to_h["indexing_timeout"]
      update!(status: "processing", metadata: metadata.to_h.except("indexing_timeout"))
    end
    return false unless status == "processing"

    VectorStore::IndexStatusJob.perform_later(self)
    true
  rescue StandardError => e
    DebugLogEntry.capture(
      category: "documents",
      level: "warn",
      message: "Couldn't queue an index poll for an uploaded document: #{e.class}",
      source: "FamilyDocument#poll_index_later",
      family: family,
      metadata: { family_document_id: id }
    )
    false
  end

  def mark_ready!
    update!(status: "ready")
  end

  def mark_error!(error_message = nil)
    update!(status: "error", metadata: (metadata || {}).merge("error" => error_message))
  end

  # A retry before the terminal status commits must still find the bytes; a poll keeps them until
  # the store reports a settled status. A household keeping uploaded files keeps them, so they can
  # be re-indexed with another embedding model.
  def purge_file_if_settled
    return false unless file.attached? && status.in?(%w[ready unreadable error])
    return false if family.ai_keep_document_files?

    # Active Storage destroys the blob record before it deletes the stored file. If that delete
    # raises, a retry would reload without an attachment and never remove the bytes. Delete the
    # bytes first (service.delete is idempotent), then the records, so either failure is retryable.
    file.blob.service.delete(file.blob.key)
    file.purge
    true
  end

  # Cleanup never changes the recorded result: a failed purge is retried by its own job.
  def purge_settled_file
    purge_file_if_settled
  rescue StandardError => e
    DebugLogEntry.capture(
      category: "documents",
      level: "warn",
      message: "Couldn't purge the uploaded file for document: #{e.class}",
      source: "FamilyDocument#purge_settled_file",
      family: family,
      metadata: { family_document_id: id }
    )
    VectorStore::PurgeDocumentFileJob.set(wait: 1.minute).perform_later(self)
  end

  def supported_extension?
    ext = File.extname(filename).downcase
    SUPPORTED_EXTENSIONS.include?(ext)
  end

  private
    def account_belongs_to_family
      return if account_id.blank? || family_id.blank?
      return if account&.family_id == family_id

      errors.add(:account, :invalid)
    end

    def purge_statement_file_later
      family.account_statements.find_by(id: metadata["account_statement_id"])&.purge_original_file_later
    end
end
