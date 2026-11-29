# frozen_string_literal: true

module BunqItem::Provided
  extend ActiveSupport::Concern

  def bunq_provider
    return nil unless credentials_configured?

    # The client keeps the whole bunq API context (RSA key pair, installation and
    # device ids, session token) on the item, so it is built from the record
    # rather than from the API key alone.
    Provider::Bunq.new(self)
  end

  # Returns credentials hash for API calls that need them passed explicitly
  def bunq_credentials
    return nil unless credentials_configured?

    {
      api_key: api_key
    }
  end
end
