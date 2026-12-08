# One connection a transport talks to: protocol, URL, key and tuning. Transports take these
# values and never read ENV, Setting or ActiveRecord themselves. Ai::Config holds them, built by
# Ai::Config.from_tables from the ai_endpoints rows (AiEndpoint#to_config).
#
# - vector_store: the endpoint offers OpenAI-style vector stores, which the `embed` route uses.
# - agent: the endpoint is an external assistant, which serves only `chat`, for families whose
#   chat mode is external. agent_settings holds its allowed emails and agent id.
# - json_mode: how chat completions ask for JSON. A route entry can override it. The Responses
#   API and Anthropic always send the schema.
# - parallel_requests: how many requests one call may have in flight. Only the Jev transport
#   fans out; nil uses its preset's default.
# - streaming: chat streams its replies. Off, for a server that can't, each round is one plain
#   request: no text until the reply is whole, and a turn that runs out of tool rounds fails.
class Ai::Config::Endpoint < Data.define(:name, :protocol, :preset, :base_url, :api_key, :extra_headers, :location,
                                         :timeout_seconds, :max_retries, :responses_api, :probe_check, :vector_store,
                                         :agent, :agent_settings, :json_mode, :parallel_requests, :exact_base_url,
                                         :streaming)
  PROTOCOLS = %i[compatible anthropic jev].freeze
  LOCATIONS = %i[local cloud].freeze
  # What a health probe checks:
  # :models lists the server's models and makes no chat call; :chat sends a tiny chat request,
  # which also catches a spent balance and a server that answers for a model it hasn't loaded.
  # :models is the default, so a probe makes no chat call unless its endpoint asks for one.
  PROBE_CHECKS = %i[models chat].freeze
  JSON_MODES = %i[auto strict json_object none].freeze

  # exact_base_url: the base URL is used as written, without the `/v1` that
  # Ai::Transport::Http.compatible_base adds (EMBEDDING_URI_BASE is taken as given).
  def initialize(name:, protocol:, preset: nil, base_url: nil, api_key: nil, extra_headers: {}, location: :cloud,
                 timeout_seconds: 60, max_retries: 0, responses_api: false, probe_check: :models, vector_store: false,
                 agent: false, agent_settings: {}, json_mode: :auto, parallel_requests: nil,
                 exact_base_url: false, streaming: true)
    protocol = protocol.to_sym
    location = location.to_sym
    probe_check = probe_check.to_sym
    json_mode = json_mode.to_sym
    raise ArgumentError, "unknown protocol #{protocol.inspect}" unless PROTOCOLS.include?(protocol)
    raise ArgumentError, "unknown location #{location.inspect}" unless LOCATIONS.include?(location)
    raise ArgumentError, "unknown probe check #{probe_check.inspect}" unless PROBE_CHECKS.include?(probe_check)
    raise ArgumentError, "unknown JSON mode #{json_mode.inspect}" unless JSON_MODES.include?(json_mode)
    parallel_requests = parallel_requests && Integer(parallel_requests)
    raise ArgumentError, "parallel_requests must be at least 1, got #{parallel_requests}" if parallel_requests&.< 1

    super(name: name.to_s, protocol:, preset: preset&.to_sym, base_url: base_url.presence, api_key: api_key.presence,
          extra_headers: extra_headers.to_h.transform_keys(&:to_s).freeze, location:, timeout_seconds: Integer(timeout_seconds),
          max_retries: Integer(max_retries), responses_api: responses_api ? true : false, probe_check:,
          vector_store: vector_store ? true : false, agent: agent ? true : false,
          agent_settings: agent_settings.to_h.transform_keys(&:to_sym).freeze, json_mode:,
          parallel_requests:, exact_base_url: exact_base_url ? true : false, streaming: streaming ? true : false)
  end

  # What the provider takes inline as a PDF ({ bytes:, pages: }), from its preset. A bigger file is
  # read through its text layer or page images instead.
  def pdf_limits = Ai::Preset.find(preset)&.pdf_limits

  # How the provider's strict mode reads a JSON schema (Ai::Schema::Dialect), from its preset.
  def schema_dialect = Ai::Preset.find(preset)&.schema_dialect

  # http is a server on a private network; https, or no URL (the provider's own), is cloud.
  def self.location_for(url)
    url.present? && URI.parse(url.to_s).scheme == "http" ? :local : :cloud
  rescue URI::InvalidURIError
    :cloud
  end

  # The RubyLLM provider a call to this endpoint goes through, which is also what prices its
  # models (Ai::Config#apply_prices). OpenRouter keeps its own provider: only it round-trips
  # reasoning_details (Gemini's thought signatures). Every other compatible server is :openai. Jev
  # isn't priced.
  def ruby_llm_provider
    case protocol
    when :anthropic then :anthropic
    when :compatible then preset == :openrouter ? :openrouter : :openai
    end
  end

  def local? = location == :local
  def agent? = agent
  def vector_store? = vector_store

  # What scrubbing removes from any text about this endpoint: the key, and every static header
  # value long enough to be a credential, since a gateway can take one in a header.
  def secrets = [ api_key, *extra_headers.values.map(&:to_s).select { _1.length >= 8 } ].compact_blank

  # Never shows the key or header values, which can carry credentials.
  def inspect
    "#<Ai::Config::Endpoint #{name} #{protocol} #{location} #{Ai::Instrumentation::Redactor.url(base_url).inspect}>"
  end
  alias_method :to_s, :inspect

  # What instrumentation may record about the endpoint.
  def to_event = { name:, protocol:, preset:, location: }.compact
end
