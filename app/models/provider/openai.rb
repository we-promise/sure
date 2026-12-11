# OpenAI and OpenAI-compatible settings, as Ai::LegacyEnvConfig and the health page read them.
# Requests go through Ai::Transport.
class Provider::Openai < Provider
  # Subclass so errors caught in this provider are raised as Provider::Openai::Error
  Error = Class.new(Provider::Error)

  DEFAULT_MODEL = "gpt-4.1".freeze
  DEFAULT_REQUEST_TIMEOUT = 60
  MIN_REQUEST_TIMEOUT = 1
  SUPPORTED_MODELS = %w[gpt-4 gpt-5 gpt-6 o1 o3].freeze
  # Models that read images, which Ai::LegacyEnvConfig reads for `vision`.
  VISION_CAPABLE_MODEL_PREFIXES = %w[gpt-4o gpt-4-turbo gpt-4.1 gpt-5 gpt-6 o1 o3].freeze
  # api.openai.com and its regional hosts (us.api.openai.com), which some keys must use
  HOSTED_API_HOST = /\A(?:[a-z0-9-]+\.)?api\.openai\.com\z/

  # Whether a base URL points at OpenAI's own API rather than an
  # OpenAI-compatible provider, so OpenAI-only features stay enabled.
  # @param uri_base [String, nil] the configured base URL
  # @return [Boolean]
  def self.hosted_endpoint?(uri_base)
    uri = URI.parse(uri_base.to_s)
    normalized_path = uri.path.to_s.sub(%r{/+\z}, "")

    uri.scheme == "https" && uri.host.to_s.downcase.match?(HOSTED_API_HOST) &&
      uri.port == 443 && normalized_path.in?([ "", "/v1" ])
  rescue URI::InvalidURIError
    false
  end

  # Whether a base URL points at an OpenAI-compatible provider other than
  # OpenAI. A blank base URL means OpenAI's default endpoint.
  # @param uri_base [String, nil] the configured base URL
  # @return [Boolean]
  def self.custom_endpoint?(uri_base)
    uri_base.present? && !hosted_endpoint?(uri_base)
  end

  # Returns the effective model that would be used by the provider.
  # Priority: explicit ENV > Setting > DEFAULT_MODEL. A blank ENV value is
  # treated as unset and falls through to the Setting.
  def self.effective_model
    configured_model = ENV["OPENAI_MODEL"].presence || Setting.openai_model
    configured_model.presence || DEFAULT_MODEL
  end

  def self.configured?
    ENV["OPENAI_ACCESS_TOKEN"].present? || Setting.openai_access_token.present?
  end

  # Effective per-request HTTP timeout for OpenAI-compatible calls.
  # Precedence matches other self-hosting settings: ENV > Setting > default.
  #
  # @return [Integer] timeout in seconds, at least MIN_REQUEST_TIMEOUT
  def self.request_timeout
    configured = ENV["OPENAI_REQUEST_TIMEOUT"].to_s.strip.to_i
    configured = Setting.openai_request_timeout.to_i unless configured.positive?
    return DEFAULT_REQUEST_TIMEOUT unless configured.positive?

    [ configured, MIN_REQUEST_TIMEOUT ].max
  end

  # Extra HTTP headers for OpenAI-compatible requests, parsed from the
  # OPENAI_EXTRA_HEADERS env var (a JSON object). ENV-only: no Setting
  # fallback. Keys and values are stringified for Faraday; blank values are
  # dropped. Nested JSON values are Ruby-inspect-stringified, not
  # JSON-serialized. Fail-closed: any parse problem yields {} plus an error
  # log (raw value never logged) so chat never breaks from bad config.
  #
  # @return [Hash<String, String>] parsed headers, {} when unset or invalid
  def self.extra_headers
    raw = ENV["OPENAI_EXTRA_HEADERS"].presence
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

  # The model a call uses when it doesn't name one.
  attr_reader :default_model

  # The token isn't kept: requests go through Ai::Transport, which reads it from Ai::Config.
  def initialize(_access_token, uri_base: nil, model: nil)
    @uri_base = uri_base.presence
    if custom_provider? && model.blank?
      raise Error, "Model is required when using a custom OpenAI‑compatible provider"
    end
    @default_model = model.presence || self.class.effective_model
  end

  def supports_model?(model)
    # If using custom uri_base, support any model
    return true if custom_provider?

    # Otherwise, check if model starts with any supported OpenAI prefix
    SUPPORTED_MODELS.any? { |prefix| model.start_with?(prefix) }
  end

  def supports_responses_endpoint?
    return @supports_responses_endpoint if defined?(@supports_responses_endpoint)

    env_override = ENV["OPENAI_SUPPORTS_RESPONSES_ENDPOINT"]
    if env_override.to_s.present?
      return @supports_responses_endpoint = ActiveModel::Type::Boolean.new.cast(env_override)
    end

    @supports_responses_endpoint = !custom_provider?
  end

  def provider_name
    custom_provider? ? "Custom OpenAI-compatible (#{@uri_base})" : "OpenAI"
  end

  def supported_models_description
    if custom_provider?
      @default_model.present? ? "configured model: #{@default_model}" : "any model"
    else
      "models starting with: #{SUPPORTED_MODELS.join(", ")}"
    end
  end

  def custom_provider?
    self.class.custom_endpoint?(@uri_base)
  end

  # Token-budget knobs. Precedence: ENV > Setting > default. Defaults match
  # Ollama's historical 2048-token baseline so local small-context models work
  # out of the box. Users on larger-context cloud models can raise via ENV or
  # via the Self-Hosting settings page.
  def context_window
    # Single source of truth shared with prompt assembly, so the assistant's
    # collapse-to-counts decision always agrees with the window used here.
    Assistant::TokenBudget.context_window
  end
end
