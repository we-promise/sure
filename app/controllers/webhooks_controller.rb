class WebhooksController < ApplicationController
  skip_before_action :verify_authenticity_token
  skip_authentication

  def plaid
    webhook_body = request.body.read
    plaid_verification_header = request.headers["Plaid-Verification"]

    client = plaid_webhook_provider(:us, webhook_body)

    client.validate_webhook!(plaid_verification_header, webhook_body)

    PlaidItem::WebhookProcessor.new(webhook_body).process

    render json: { received: true }, status: :ok
  rescue => error
    Sentry.capture_exception(error)
    Rails.logger.error("Webhook error: #{error.class} - #{error.message}")
    render json: { error: "Invalid webhook" }, status: :bad_request
  end

  def plaid_eu
    webhook_body = request.body.read
    plaid_verification_header = request.headers["Plaid-Verification"]

    client = plaid_webhook_provider(:eu, webhook_body)

    client.validate_webhook!(plaid_verification_header, webhook_body)

    PlaidItem::WebhookProcessor.new(webhook_body).process

    render json: { received: true }, status: :ok
  rescue => error
    Sentry.capture_exception(error)
    Rails.logger.error("Webhook error: #{error.class} - #{error.message}")
    render json: { error: "Invalid webhook" }, status: :bad_request
  end

  def stripe
    stripe_provider = Provider::Registry.get_provider(:stripe)

    begin
      webhook_body = request.body.read
      sig_header = request.env["HTTP_STRIPE_SIGNATURE"]

      stripe_provider.process_webhook_later(webhook_body, sig_header)

      head :ok
    rescue JSON::ParserError => error
      Sentry.capture_exception(error)
      Rails.logger.error "JSON parser error: #{error.message}"
      head :bad_request
    rescue Stripe::SignatureVerificationError => error
      Sentry.capture_exception(error)
      Rails.logger.error "Stripe signature verification error: #{error.message}"
      head :bad_request
    end
  end

  private
    # Verifies with the keys of the item the webhook names, since a family key
    # set is a different Plaid client from the instance's. An item on the
    # instance's keys, or one we don't know, uses the endpoint's region keys,
    # as before. The item id is read before verification, but it only picks
    # which keys check Plaid's signature.
    def plaid_webhook_provider(region, webhook_body)
      item_id = JSON.parse(webhook_body)["item_id"] if webhook_body.present?
      plaid_credential = PlaidItem.find_by(plaid_id: item_id)&.plaid_credential if item_id.present?

      provider = plaid_credential&.provider || Provider::Registry.plaid_provider_for_region(region)
      raise ArgumentError, "No Plaid keys to verify the webhook with" unless provider

      provider
    end
end
