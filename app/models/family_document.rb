class FamilyDocument < ApplicationRecord
  belongs_to :family
  # Optional: a tax return or a contract belongs to the family, not to one
  # account. Only a document that names an account is filtered on it.
  belongs_to :account, optional: true

  has_one_attached :file

  SUPPORTED_EXTENSIONS = VectorStore::Base::SUPPORTED_EXTENSIONS

  validates :filename, presence: true
  # unreadable: indexed with no text (a scan an OpenAI store's file search can't read).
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

  # The documents a user may see: those on an account they can reach, and those with no account.
  # The store is family-wide, so this is the only filter between members. A statement not yet
  # matched to an account follows AccountStatement#viewable_by?: statement managers only. Other
  # documents without an account (a tax return) are the whole family's, except a PDF processed
  # before documents recorded their statement: it carries only its document type and could come
  # from any account, so nobody sees it.
  scope :visible_to, ->(user) {
    unlinked = where(account_id: nil).where.not(UNKNOWN_STATEMENT)
    unlinked = unlinked.where("metadata->>'account_statement_id' IS NULL") unless AccountStatement.statement_manager?(user)

    unlinked.or(where(account_id: Account.accessible_by(user).select(:id)))
  }
  # Those whose indexing succeeded: an error or unreadable one has nothing usable.
  scope :readable_by, ->(user) { visible_to(user).where(status: "ready") }
  # Uploads from the imports page whose indexing failed lately. A PDF import's copy reports on its import.
  scope :failed_uploads_visible_to, ->(user) {
    visible_to(user).search_copies.where(status: "error", updated_at: 7.days.ago..)
                    .where("metadata->>'pdf_import_id' IS NULL")
  }

  # Watches an asynchronous index until it settles (VectorStore::IndexStatusJob). The enqueue runs
  # after commit, so a queue failure must not fail the insert: the row and its file are already in
  # the store and can be polled again.
  after_create_commit :poll_index_later, if: -> { status == "processing" }

  # An indexing job holds its pending row this long. After it, the job is presumed lost.
  INDEXING_CLAIM_TTL = 1.hour

  # Recovery for work whose job was lost: a copy still `processing` whose poll was lost (polling
  # again is harmless), an upload whose enqueue raised, and an upload left pending with no live job.
  def self.requeue_index_polls
    where(status: "processing").find_each(&:poll_index_later)
    where.not("metadata->>'enqueue_error' IS NULL")
         .or(where(status: "pending", updated_at: ...INDEXING_CLAIM_TTL.ago))
         .find_each(&:index_again_later)
  end

  # Sends a kept upload to IndexFamilyDocumentJob again. The enqueue runs after the row lock is
  # released, so a queue error lands here and the sweep goes on to the next row.
  def index_again_later
    resend = with_lock do
      if metadata.to_h["enqueue_error"].present?
        # The bytes were kept because the enqueue outcome was unknown. The marker stays until a
        # job claims the row, so a rejected retry stays selectable.
        next false unless status.in?(%w[pending error])

        update!(status: "pending") unless status == "pending"
        true
      else
        status == "pending" && !indexing_claimed? && updated_at < INDEXING_CLAIM_TTL.ago
      end
    end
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

      update!(metadata: metadata.to_h.except("enqueue_error", "error")
                                    .merge("indexing_since" => Time.current.iso8601))
      true
    end
  end

  # A job that has to wait (Ai::Error::Busy) gives the row back for its retry.
  def release_indexing_claim!
    with_lock { update!(metadata: metadata.to_h.except("indexing_since")) if status == "pending" }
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
  # the store reports a settled status. An uncertain enqueue keeps them until the retry actually
  # indexes, so an accepted job must not purge them out from under that retry.
  def purge_file_if_settled
    return false if metadata.to_h["enqueue_error"].present?
    return false unless file.attached? && status.in?(%w[ready unreadable error])

    # Active Storage destroys the blob record before it deletes the stored file. If that delete
    # raises, a retry would reload without an attachment and never remove the bytes. Delete the
    # bytes first (service.delete is idempotent), then the records, so either failure is retryable.
    file.blob.service.delete(file.blob.key)
    file.purge
    true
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
end
