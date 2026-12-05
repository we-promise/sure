class Assistant::Function::CreateTransactionAttachmentUpload < Assistant::Function
  TTL = 10.minutes
  PurgeSchedulingError = Class.new(StandardError)

  class << self
    def name = "create_transaction_attachment_upload"

    def description
      <<~TEXT
        Prepare a one-time upload for a transaction receipt. This returns an upload_id
        and URL. Use a shell tool to POST the file to that URL with curl (Content-Type:
        application/octet-stream).

        Example command: curl --fail-with-body \
          --request POST \
          --header "Content-Type: application/octet-stream" \
          --data-binary @"/path/to/receipt.jpg" \
          "UPLOAD_URL_FROM_TOOL"

        Then, pass upload_id to update_transaction. The upload expires after 10 minutes
        unless attached to a transaction.

      TEXT
    end
  end

  def params_schema
    build_schema(required: [ "filename" ], properties: { filename: { type: "string" } })
  end

  def call(params = {})
    filename = File.basename(params["filename"].to_s.strip)
    return error("filename_required", "Please provide a filename.") if filename.blank?
    url_options = upload_url_options
    return error("upload_url_unavailable", "Configure APP_URL or APP_DOMAIN with the public Sure address before creating uploads.") unless url_options

    pending = PendingTransactionAttachment.create!(user:, family:, filename:, expires_at: TTL.from_now)
    schedule_purge(pending)
    { success: true, upload_id: pending.upload_id, upload_url: Rails.application.routes.url_helpers.transaction_attachment_upload_url(token: pending.upload_id, **url_options), expires_in_seconds: TTL.to_i, max_bytes: Transaction::MAX_ATTACHMENT_SIZE }
  rescue PurgeSchedulingError
    error("purge_scheduling_failed", "The upload could not be prepared. Please try again.")
  rescue ActiveRecord::RecordInvalid => e
    error("validation_failed", e.record.errors.full_messages.join("; "))
  end

  private
    def schedule_purge(pending)
      ActiveRecord.after_all_transactions_commit do
        attempted_job = nil
        PurgePendingTransactionAttachmentJob.set(wait: TTL).perform_later(pending.id) { |job| attempted_job = job }

        unless attempted_job&.successfully_enqueued?
          raise attempted_job&.enqueue_error || ActiveJob::EnqueueError.new("PurgePendingTransactionAttachmentJob was not enqueued")
        end
      rescue StandardError
        pending.destroy! if pending.persisted?
        raise PurgeSchedulingError
      end
    end

    def upload_url_options
      current_options = ActiveStorage::Current.url_options
      return current_options.slice(:host, :protocol, :port) if current_options&.dig(:host).present?

      configured_url = ENV["APP_URL"].presence
      if configured_url
        uri = URI.parse(configured_url)
        return unless uri.is_a?(URI::HTTP) && uri.host.present?

        return { host: uri.host, protocol: uri.scheme, port: uri.port == uri.default_port ? nil : uri.port }.compact
      end

      host = ENV["APP_DOMAIN"].presence || Rails.application.config.action_mailer.default_url_options[:host].presence
      return if host.blank?

      { host:, protocol: "https" }
    rescue URI::InvalidURIError
      nil
    end

    def error(key, message) = { success: false, error: key, message: message }
end
