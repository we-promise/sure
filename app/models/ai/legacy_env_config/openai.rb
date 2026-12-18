# How the deprecated ENV and hostings settings resolve OpenAI and OpenAI-compatible values, as the
# old provider classes resolved them. Ai::LegacyEnvConfig builds its endpoint from these.
module Ai::LegacyEnvConfig::Openai
  DEFAULT_MODEL = "gpt-4.1".freeze
  DEFAULT_REQUEST_TIMEOUT = 60
  MIN_REQUEST_TIMEOUT = 1
  SUPPORTED_MODELS = %w[gpt-4 gpt-5 gpt-6 o1 o3].freeze
  # Models that read images, which Ai::LegacyEnvConfig reads for `vision`.
  VISION_CAPABLE_MODEL_PREFIXES = %w[gpt-4o gpt-4-turbo gpt-4.1 gpt-5 gpt-6 o1 o3].freeze
  # api.openai.com and its regional hosts (us.api.openai.com), which some keys must use
  HOSTED_API_HOST = /\A(?:[a-z0-9-]+\.)?api\.openai\.com\z/

  module_function

  # Whether a base URL points at OpenAI's own API rather than an OpenAI-compatible server.
  def hosted_endpoint?(uri_base)
    uri = URI.parse(uri_base.to_s)
    normalized_path = uri.path.to_s.sub(%r{/+\z}, "")

    uri.scheme == "https" && uri.host.to_s.downcase.match?(HOSTED_API_HOST) &&
      uri.port == 443 && normalized_path.in?([ "", "/v1" ])
  rescue URI::InvalidURIError
    false
  end

  # Whether a base URL points at a server other than OpenAI's. Blank means OpenAI's own.
  def custom_endpoint?(uri_base) = uri_base.present? && !hosted_endpoint?(uri_base)

  # OPENAI_MODEL, then the saved setting, then DEFAULT_MODEL.
  def effective_model(inputs = Ai::LegacyEnvConfig::Inputs.live) = inputs.value("OPENAI_MODEL", :openai_model) || DEFAULT_MODEL

  # OPENAI_REQUEST_TIMEOUT, then the saved setting, then the default; at least MIN_REQUEST_TIMEOUT.
  def request_timeout(inputs = Ai::LegacyEnvConfig::Inputs.live)
    configured = inputs.positive("OPENAI_REQUEST_TIMEOUT", :openai_request_timeout)
    return DEFAULT_REQUEST_TIMEOUT unless configured

    [ configured, MIN_REQUEST_TIMEOUT ].max
  end

  # OPENAI_EXTRA_HEADERS (a JSON object; ENV only), keys and values as strings, blanks dropped.
  # Anything else gives {} and an error log that never shows the raw value.
  def extra_headers(inputs = Ai::LegacyEnvConfig::Inputs.live)
    raw = inputs.env("OPENAI_EXTRA_HEADERS")
    return {} unless raw

    parsed = JSON.parse(raw)
    unless parsed.is_a?(Hash)
      Rails.logger.error("OPENAI_EXTRA_HEADERS must be a JSON object; ignoring")
      return {}
    end
    parsed.transform_keys(&:to_s).transform_values(&:to_s).compact_blank
  rescue JSON::ParserError, TypeError
    Rails.logger.error("OPENAI_EXTRA_HEADERS is not valid JSON; ignoring")
    {}
  end

  # OPENAI_SUPPORTS_RESPONSES_ENDPOINT, else whether the URL is OpenAI's own.
  def supports_responses_endpoint?(uri_base, inputs = Ai::LegacyEnvConfig::Inputs.live)
    override = inputs.env("OPENAI_SUPPORTS_RESPONSES_ENDPOINT")
    override ? ActiveModel::Type::Boolean.new.cast(override) : !custom_endpoint?(uri_base)
  end
end
