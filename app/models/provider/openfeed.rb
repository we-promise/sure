# frozen_string_literal: true

class Provider::Openfeed
  API_URL = "https://api.openfeed.au"

  class Error < StandardError
    attr_reader :error_type

    # Names only the status and code, because the body can hold account data
    def self.from_response(response, error_type = :unexpected_response)
      new([ "openfeed answered #{response.status}", response.code ].compact.join(": "), error_type)
    end

    def initialize(message, error_type = :unknown)
      super(message)
      @error_type = error_type
    end
  end

  class ConfigurationError < Error; end
  # The family has to sign in again
  class AuthenticationError < Error; end
  # Worth another attempt
  class TransientError < Error; end
  class RateLimitError < TransientError; end
  class ServerError < TransientError; end
end
