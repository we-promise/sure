# A receipt, bill or invoice a family member photographed or uploaded, and the state of turning
# it into a transaction on the account they picked.
class ReceiptScan < ApplicationRecord
  include Ai::PdfReading::Remembered

  MAX_FILES = 5
  MAX_FILE_SIZE = 10.megabytes
  ACCEPTED_CONTENT_TYPES = %w[image/jpeg image/png image/webp image/heic image/heif application/pdf].freeze
  # Days either side of the receipt date in which a bank transaction counts as the same payment.
  MATCH_DATE_WINDOW = 3
  # Ways of paying whose receipt total is not one bank charge: in cash, or partly in cash
  # (the reading gives no card share).
  NOT_ONE_BANK_CHARGE = %w[cash mixed].freeze

  belongs_to :family
  belongs_to :account
  # Who uploaded it; nil once that member is removed.
  belongs_to :user, optional: true
  # What was read, and the link to the transaction the receipt is on.
  has_one :purchase, inverse_of: :receipt_scan
  has_one :linked_transaction, through: :purchase

  # The file that is read: the first one uploaded. Every uploaded file is an attachment of the
  # transaction, this one too. A blob is deleted once neither holds it: see purge_unshared_file.
  has_one_attached :file, dependent: false

  before_save :derive_matchable
  before_destroy :release_file
  after_destroy_commit :purge_unshared_file

  enum :status, {
    processing: "processing",
    completed: "completed",
    needs_review: "needs_review",
    failed: "failed"
  }, validate: true

  validate :account_belongs_to_family

  scope :read, -> { where.not(status: :processing) }
  scope :unmatchable, -> { where(matchable: false) }

  InvalidUpload = Class.new(StandardError)

  class << self
    # Whether receipts can be read for this family and user: the uploader allows AI, and a photo
    # can be read on the routes, by a model that reads images or as an OCR route's transcription.
    def extraction_available?(family:, user:)
      plan = Ai.plan(:scan_receipt, family:, user:)
      return false unless plan

      models = plan.routes.map(&:model)
      readers = models.select { _1.capable?(:structured_output) }
      readers.any? { _1.capable?(:vision) } || (readers.any? && models.any? { _1.capable?(:ocr) })
    end

    # Only a string can be a code.
    def known_currency?(code)
      code.is_a?(String) && code.present? && Money::Currency.new(code).present?
    rescue Money::Currency::UnknownCurrencyError
      false
    end

    # Stores the files, photos cleaned, and gives the user a "Processing receipt…" transaction on
    # the account right away, with the run that reads the first file (ReceiptScan::Processor)
    # queued once it commits. The files are uploaded first, so the run never reads a scan without
    # its file. The caller authorizes the account. client_upload_id: the client's id for this
    # upload (see Api::V1::ReceiptsController#create); unique per user.
    def create_from_upload!(family:, user:, account:, uploads:, client_upload_id: nil)
      blobs = []
      stored_files!(Array(uploads).compact).each do |file|
        # create_and_upload! in two steps: the blob row is saved before its bytes go up, so it is
        # kept in `blobs` first and purged with the others when the upload fails.
        blob = ActiveStorage::Blob.create_after_unfurling!(**file)
        blobs << blob
        blob.upload_without_unfurling(file[:io])
      end

      transaction do
        # Reloads the account's family under the lock, so a transfer that just committed fails
        # the family check instead of leaving the scan in the old family. The uploader is
        # locked first, in the order User#transfer_to_family! takes them.
        user.lock!
        account.lock!
        # Access is checked again under the locks: a member removed from the account since the
        # caller checked can't add to it, nor to one moved to another family or being deleted.
        raise InvalidUpload, I18n.t("receipt_scans.errors.account_not_writable") unless Account.writable_by(user).visible.exists?(account.id)
        raise InvalidUpload, I18n.t("receipt_scans.errors.account_not_writable") unless account.family_id == family.id

        scan = create!(family:, user:, account:, client_upload_id:)
        scan.file.attach(blobs.first)
        entry = account.entries.create!(
          name: I18n.t("receipt_scans.placeholder_name"),
          # The family's day, which the receipt's date is checked against too.
          date: family.local_date,
          amount: 0,
          currency: account.currency,
          entryable: Transaction.new
        )
        entry.entryable.attachments.attach(blobs)
        # Empty until the reading fills it in.
        scan.create_purchase!(family:, user:, source: :receipt, linked_transaction: entry.entryable)
        Ai::GenerationRun.enqueue(:scan_receipt, family:, ids: [ scan.id ])
        scan
      end
    rescue StandardError
      blobs.each { discard_unattached(_1) }
      raise
    end

    private
      # A file stored for an upload that failed. Cleaning it up never replaces the upload's own
      # error: a queue that can't take the purge has it deleted here instead.
      def discard_unattached(blob)
        return if blob.attachments.exists?

        begin
          blob.purge_later
        rescue StandardError
          blob.purge
        end
      rescue StandardError => error
        Rails.error.report(error, handled: true, context: { blob_id: blob.id })
      end

      def stored_files!(uploads)
        raise InvalidUpload, I18n.t("receipt_scans.errors.no_files") if uploads.empty?
        raise InvalidUpload, I18n.t("receipt_scans.errors.too_many_files", count: MAX_FILES) if uploads.size > MAX_FILES

        uploads.each_with_index.map do |upload, index|
          raise InvalidUpload, I18n.t("receipt_scans.errors.not_a_file") unless upload.respond_to?(:original_filename) && upload.respond_to?(:read)

          if upload.size > MAX_FILE_SIZE
            raise InvalidUpload, I18n.t("receipt_scans.errors.too_large", size: MAX_FILE_SIZE / 1.megabyte)
          end

          stored_file(upload, read: index.zero?)
        end
      end

      # A photo as its cleaned copy (upright, smaller, without its metadata and location), a PDF
      # as it came. Only the file that is read has a page cap.
      def stored_file(upload, read:)
        file = DocumentFile.new(upload.read, content_type: upload.content_type, filename: upload.original_filename)
        if file.image?
          { io: StringIO.new(file.clean_image), content_type: DocumentFile::ImageCleaner::CONTENT_TYPE,
            filename: "#{File.basename(file.filename, ".*")}.jpg" }
        elsif file.pdf?
          pages = file.page_count   # raises for bytes that aren't a PDF
          if read && pages > Ai::Generations::ScanReceipt::MAX_PAGES
            raise InvalidUpload, I18n.t("receipt_scans.errors.too_many_pages", filename: file.filename, count: Ai::Generations::ScanReceipt::MAX_PAGES)
          end

          { io: StringIO.new(file.data), content_type: DocumentFile::PDF, filename: file.filename }
        else
          raise InvalidUpload, I18n.t("receipt_scans.errors.unsupported_file", filename: upload.original_filename)
        end
      rescue DocumentFile::Error
        raise InvalidUpload, I18n.t("receipt_scans.errors.unsupported_file", filename: upload.original_filename)
      end
  end

  def flag!(reason_key, **details)
    update!(
      status: :needs_review,
      review_reasons: review_reasons + [ { "reason" => reason_key.to_s, **details.deep_stringify_keys } ]
    )
  end

  private
    # A reading flagged with a reason ReceiptScan::Processor::UNMATCHABLE_REASONS names is not
    # matched to a bank entry from either side.
    def derive_matchable
      self.matchable = review_reasons.none? { ReceiptScan::Processor::UNMATCHABLE_REASONS.include?(_1["reason"]) }
    end

    def release_file
      @released_blob_id = file_attachment&.blob_id
      file_attachment&.delete
    end

    def purge_unshared_file
      ActiveStorage::Blob.where(id: @released_blob_id).where.missing(:attachments).find_each(&:purge_later)
    end

    def account_belongs_to_family
      return if account.nil? || family.nil?

      errors.add(:account, :invalid) unless account.family_id == family_id
    end
end
