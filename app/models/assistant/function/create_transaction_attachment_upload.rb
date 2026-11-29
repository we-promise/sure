class Assistant::Function::CreateTransactionAttachmentUpload < Assistant::Function
  TTL = 10.minutes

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
    pending = PendingTransactionAttachment.create!(user:, family:, filename:, expires_at: TTL.from_now)
    PurgePendingTransactionAttachmentJob.set(wait: TTL).perform_later(pending)
    { success: true, upload_id: pending.upload_id, upload_url: Rails.application.routes.url_helpers.transaction_attachment_upload_url(token: pending.upload_id, host: default_url_host, protocol: default_url_protocol), expires_in_seconds: TTL.to_i, max_bytes: Transaction::MAX_ATTACHMENT_SIZE }
  rescue ActiveRecord::RecordInvalid => e
    error("validation_failed", e.record.errors.full_messages.join("; "))
  end

  private
    def default_url_host
      ENV["APP_URL"].presence || Rails.application.config.action_mailer.default_url_options[:host] || ""
    end

    def default_url_protocol = default_url_host.start_with?("localhost") ? "http" : "https"

    def error(key, message) = { success: false, error: key, message: message }
end
