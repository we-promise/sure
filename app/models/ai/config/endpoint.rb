# One connection a transport talks to: protocol, URL, key and tuning. Transports take these
# values and never read ENV, Setting or ActiveRecord themselves. Ai::Config holds them, built by
# Ai::Config.from_tables from the ai_endpoints rows (AiEndpoint#to_config).
#
# - extra_headers, server_key_headers: sent with every request, and only with the server's own key.
# - vector_store: the endpoint offers OpenAI-style vector stores, which the `embed` route uses.
# - agent: the endpoint is an external assistant, which serves only `chat`, for families whose
#   chat mode is external. agent_settings holds its allowed emails and agent id.
# - json_mode: how chat completions ask for JSON. A route entry can override it. The Responses
#   API and Anthropic always send the schema.
# - parallel_requests: how many requests one call may have in flight. Only the Jev transport
#   fans out; nil uses its preset's default.
# - exact_base_url: the base URL is used as written, without the `/v1` that
#   Ai::Transport::Http.compatible_base adds (EMBEDDING_URI_BASE is taken as given).
# - streaming: chat streams its replies. Off, for a server that can't, each round is one plain
#   request: no text until the reply is whole, and a turn that runs out of tool rounds fails.
# - monthly_cost_cap: US dollars a calendar month (UTC) of everyone's calls on this endpoint's key
#   may cost before its paid models stop (Ai::Spend); nil sets no limit.
class Ai::Config::Endpoint < Data.define(:name, :protocol, :preset, :base_url, :api_key, :extra_headers, :server_key_headers, :location,
                                         :timeout_seconds, :max_retries, :responses_api, :probe_check, :vector_store,
                                         :agent, :agent_settings, :json_mode, :parallel_requests, :exact_base_url,
                                         :streaming, :monthly_cost_cap)
  PROTOCOLS = %i[compatible anthropic jev].freeze
  LOCATIONS = %i[local cloud].freeze
  # What a health probe checks:
  # :models lists the server's models and makes no chat call; :chat sends a tiny chat request,
  # which also catches a spent balance and a server that answers for a model it hasn't loaded.
  # :models is the default, so a probe makes no chat call unless its endpoint asks for one.
  PROBE_CHECKS = %i[models chat].freeze
  JSON_MODES = %i[auto strict json_object none].freeze

  def initialize(name:, protocol:, preset: nil, base_url: nil, api_key: nil, extra_headers: {}, server_key_headers: {}, location: :cloud,
                 timeout_seconds: 60, max_retries: 0, responses_api: false, probe_check: :models, vector_store: false,
                 agent: false, agent_settings: {}, json_mode: :auto, parallel_requests: nil,
                 exact_base_url: false, streaming: true, monthly_cost_cap: nil)
    protocol = one_of(PROTOCOLS, protocol, "protocol")
    location = one_of(LOCATIONS, location, "location")
    probe_check = one_of(PROBE_CHECKS, probe_check, "probe check")
    json_mode = one_of(JSON_MODES, json_mode, "JSON mode")
    parallel_requests = parallel_requests && Integer(parallel_requests)
    raise ArgumentError, "parallel_requests must be at least 1, got #{parallel_requests}" if parallel_requests&.< 1
    monthly_cost_cap = monthly_cost_cap.presence && Float(monthly_cost_cap)
    if monthly_cost_cap && !(monthly_cost_cap.finite? && monthly_cost_cap >= 0)
      raise ArgumentError, "monthly_cost_cap must be zero or more, got #{monthly_cost_cap}"
    end

    super(name: name.to_s, protocol:, preset: preset.presence&.to_s&.to_sym, base_url: base_url.presence, api_key: api_key.presence,
          extra_headers: extra_headers.to_h.transform_keys(&:to_s).freeze,
          server_key_headers: server_key_headers.to_h.transform_keys(&:to_s).freeze, location:, timeout_seconds: Integer(timeout_seconds),
          max_retries: Integer(max_retries), responses_api: flag(responses_api, "responses_api"), probe_check:,
          vector_store: flag(vector_store, "vector_store"), agent: flag(agent, "agent"),
          agent_settings: agent_settings.to_h.transform_keys(&:to_sym).freeze, json_mode:,
          parallel_requests:, exact_base_url: flag(exact_base_url, "exact_base_url"), streaming: flag(streaming, "streaming"),
          monthly_cost_cap:)
  end

  # What the provider takes inline as a PDF ({ bytes:, pages: }), from its preset. A bigger file is
  # read through its text layer or page images instead.
  def pdf_limits = Ai::Preset.find(preset)&.pdf_limits

  # How the provider's strict mode reads a JSON schema (Ai::Schema::Dialect), from its preset.
  def schema_dialect = Ai::Preset.find(preset)&.schema_dialect

  # How its server is asked for a model's context window (Ai::ServerInfo), from its preset.
  def context_probe = Ai::Preset.find(preset)&.context_probe

  # http is a server on a private network; https, or no URL (the provider's own), is cloud.
  def self.location_for(url)
    url.present? && URI.parse(url.to_s).scheme == "http" ? :local : :cloud
  rescue URI::InvalidURIError
    :cloud
  end

  # The RubyLLM provider a call to this endpoint goes through, which says how to talk to it, not
  # who bills for it (#registry_provider). OpenRouter keeps its own provider: only it round-trips
  # reasoning_details (Gemini's thought signatures). Every other compatible server is :openai.
  def ruby_llm_provider
    case protocol
    when :anthropic then :anthropic
    when :compatible then preset == :openrouter ? :openrouter : :openai
    end
  end

  # Whose price list in RubyLLM's registry its models are on: its preset's provider, else the one
  # its URL belongs to. A gateway Sure doesn't know is read as reselling OpenAI's models. Jev has
  # no list.
  def registry_provider
    case protocol
    when :anthropic then :anthropic
    when :compatible then preset || Ai::Preset.compatible_at(base_url)&.key || :openai
    end
  end

  # The name with case and punctuation folded, which no other endpoint may share
  # (Ai::Config::Structure): the providers below and the export's variables are named from it.
  def key = name.downcase.gsub(/[^a-z0-9]+/, "_")

  # The RubyLLM provider chat registers for this endpoint alone (Ai::Transport::RubyLlmAdapter).
  # RubyLLM keeps one provider's reasoning and thought signatures from reaching another, so the
  # slug carries the base URL's digest: a new URL is a new gateway and never receives the old one's.
  # The key isn't part of it, since a rotated key reaches the same gateway.
  def chat_provider = :"sure_#{provider_name}_#{base_url_digest}"

  # Eight hex characters of the SHA-256 of the base URL as scheme, host, port, path (without a
  # trailing slash) and query, so spelling the same URL differently keeps the slug, and a query that
  # picks another gateway or tenant changes it.
  def base_url_digest
    Digest::SHA256.hexdigest(normalised_base_url).first(8)
  end

  # The RubyLLM provider embeddings go through when the endpoint has static headers, which
  # RubyLLM's embed can't send per request (Ai::Transport::Compatible#embed_provider); nil without
  # them. Its name carries the headers' digest, so a call that began before a reload changed them
  # never resolves the new class.
  def embed_provider
    static = Ai::Transport::Http.headers(self)
    :"sure_embed_#{provider_name}_#{Digest::SHA256.hexdigest(static.sort.to_json).first(12)}" if static.any?
  end

  def local? = location == :local

  # An OpenAI-compatible server that isn't OpenAI's own.
  def custom_server? = protocol == :compatible && (preset == :openrouter || Ai::LegacyEnvConfig::Openai.custom_endpoint?(base_url))

  # Every header a call to this endpoint sends.
  def headers = merge_headers(extra_headers, server_key_headers)

  # This endpoint as a household's calls see it: its key in place of the server's, without the
  # headers meant for the server's, and with its own, which never replace one every request sends.
  def for_household(api_key:, extra_headers:)
    with(api_key:, extra_headers: merge_headers(extra_headers, self.extra_headers), server_key_headers: {})
  end

  def agent? = agent
  def vector_store? = vector_store

  # What scrubbing removes from any text about this endpoint: the key, and every static header
  # value long enough to be a credential, since a gateway can take one in a header.
  def secrets = [ api_key, *headers.values.map(&:to_s).select { _1.length >= 8 } ].compact_blank

  # Never shows the key or header values, which can carry credentials.
  def inspect
    "#<Ai::Config::Endpoint #{name} #{protocol} #{location} #{Ai::Instrumentation::Redactor.url(base_url).inspect}>"
  end
  alias_method :to_s, :inspect

  # What instrumentation may record about the endpoint.
  def to_event = { name:, protocol:, preset:, location: }.compact

  private
    # Header names ignore case, so a name in both is sent once, as `winners` has it.
    def merge_headers(headers, winners)
      headers.reject { |name, _| winners.any? { |winner, _| winner.casecmp?(name) } }.merge(winners)
    end

    def normalised_base_url
      uri = URI.parse(base_url.to_s)
      return base_url.to_s unless uri.host

      "#{uri.scheme.to_s.downcase}://#{uri.host.downcase}:#{uri.port}#{uri.path.sub(%r{/+\z}, "")}#{"?#{uri.query}" if uri.query.present?}"
    rescue URI::InvalidURIError
      base_url.to_s
    end

    # RubyLLM makes method names from it, and parameterize keeps hyphens.
    def provider_name = name.parameterize(separator: "_").tr("-", "_")

    def one_of(allowed, value, what)
      symbol = value.to_sym if value.is_a?(String) || value.is_a?(Symbol)
      raise ArgumentError, "unknown #{what} #{value.inspect}" unless allowed.include?(symbol)

      symbol
    end

    # A ${VAR} reaches here as the string it holds, and "false" would read as true.
    def flag(value, what)
      raise ArgumentError, "#{what} must be true or false, got #{value.inspect}" unless value.in?([ true, false ])

      value
    end
end
