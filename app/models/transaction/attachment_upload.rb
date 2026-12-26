# frozen_string_literal: true

class Transaction::AttachmentUpload
  # Bound hashing work even if a client repeats every file in a full batch.
  MAX_UPLOAD_PARTS = 2 * Transaction::MAX_ATTACHMENTS_PER_TRANSACTION

  Invalid = Class.new(StandardError)
  InvalidFile = Class.new(Invalid)
  Upload = Data.define(:file, :content_type, :digest)

  def initialize(transaction)
    @transaction = transaction
  end

  def call(files, deduplicate: true)
    raise Invalid, I18n.t("transactions.attachments.no_files_selected") if files.empty?
    if files.size > MAX_UPLOAD_PARTS && deduplicate
      raise Invalid, I18n.t("transactions.attachments.too_many_parts", count: MAX_UPLOAD_PARTS)
    end
    check_count!(files.size) unless deduplicate
    uploads = files.map.with_index(1) { |file, index| prepare(file, index) }
    uploads = uploads.uniq(&:digest) if deduplicate

    staged = {}
    begin
      # Recheck under the lock after storage I/O. Each pass stages at least
      # one more file, even if a previously matched attachment was deleted.
      loop do
        missing = []
        result = @transaction.with_lock do
          existing = @transaction.attachments_attachments.includes(:blob).order(:created_at, :id).to_a
          # Web uploads can add identical files. Keep the first match for API retries.
          by_digest = {}
          existing.each { |item| by_digest[item.blob.metadata["sha256"]] ||= item } if deduplicate
          fresh = uploads.reject { |upload| by_digest.key?(upload.digest) }
          check_count!(existing.size + fresh.size)
          missing = fresh.reject { |upload| staged.key?(upload) }
          next if missing.any?

          added = fresh.empty? ? [] : attach!(staged.values_at(*fresh))
          next added unless deduplicate

          added.each { |item| by_digest[item.blob.metadata.fetch("sha256")] = item }
          uploads.map { |upload| by_digest.fetch(upload.digest) }
        end
        if result
          staged.delete_if { |_, blob| result.any? { |item| item.blob_id == blob.id } }
          return result
        end

        missing.each { |upload| stage!(upload, staged) }
      end
    ensure
      staged.each_value { |blob| discard(blob) }
    end
  end

  private
    def check_count!(count)
      limit = Transaction::MAX_ATTACHMENTS_PER_TRANSACTION
      raise Invalid, I18n.t("transactions.attachments.cannot_exceed", count: limit) if count > limit
    end

    def prepare(file, index)
      unless file.is_a?(ActionDispatch::Http::UploadedFile)
        raise Invalid, I18n.t("transactions.attachments.no_files_selected")
      end

      invalid_file!(:empty_file, index:) if file.size.zero?
      if file.size > Transaction::MAX_ATTACHMENT_SIZE
        invalid_file!(:too_large, index:, max_mb: Transaction::MAX_ATTACHMENT_SIZE / 1.megabyte)
      end

      # Neither the multipart header nor the filename proves the file type.
      content_type = Marcel::MimeType.for(file.tempfile)
      unless Transaction::ALLOWED_CONTENT_TYPES.include?(content_type)
        invalid_file!(:invalid_format, index:, file_format: content_type)
      end

      Upload.new(file, content_type, Digest::SHA256.file(file.path).hexdigest)
    end

    def invalid_file!(error, **options)
      raise InvalidFile, @transaction.errors.generate_message(:attachments, error, **options)
    end

    def stage!(upload, staged)
      upload.file.rewind
      # Reserve the key and track it for cleanup before writing any bytes.
      blob = ActiveStorage::Blob.create_after_unfurling!(
        io: upload.file.tempfile, filename: upload.file.original_filename,
        content_type: upload.content_type, identify: false, metadata: { "sha256" => upload.digest }
      )
      staged[upload] = blob
      blob.upload_without_unfurling(upload.file.tempfile)
    end

    def discard(blob)
      Transaction::DiscardAttachmentJob.perform_now(blob.id)
    rescue StandardError => e
      Rails.logger.error "Transaction attachment cleanup failed for blob #{blob.id}: #{e.class}"
    end

    def attach!(blobs)
      @transaction.attachments = @transaction.attachments.blobs + blobs
      @transaction.save!
      @transaction.attachments_attachments.where(blob: blobs).includes(:blob).to_a
    end
end
