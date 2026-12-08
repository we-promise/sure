# This capability-only media route must not invoke web/session authentication.
# API authorization controls who receives a token; it grants only this logo's
# small variant, never a general Active Storage blob or transformation.
class MerchantLogosController < ActionController::Base
  rescue_from ActiveRecord::RecordNotFound, ActiveSupport::MessageVerifier::InvalidSignature do
    head :not_found
  end

  def show
    attachment_id, blob_id = Merchant.logo_verifier.verify(params[:token])
    attachment = ActiveStorage::Attachment.find(attachment_id)
    unless attachment.blob_id == blob_id && attachment.record_type == "Merchant" && attachment.name == "logo" &&
        attachment.record.is_a?(Merchant) && FamilyMerchant::LOGO_CONTENT_TYPES.include?(attachment.blob.content_type)
      raise ActiveRecord::RecordNotFound
    end

    # Fetch through the storage adapter, not a disk/representation redirect:
    # those routes require browser cookies even when their URL is signed.
    data = attachment.variant(:small).processed.download
    expires_in 1.minute, public: false
    response.headers["X-Content-Type-Options"] = "nosniff"
    send_data data, type: "image/webp", disposition: "inline", filename: "merchant-logo.webp"
  end
end
