# Every AI HTTP client is built here: the endpoint's timeout and headers, TLS
# settings, and the proxy, resolved once. A contract test checks that nothing under
# app/models/ai/ builds a client anywhere else.
#
# Proxy coverage: RubyLLM's contexts, the ruby-openai clients built below (health
# probes). The anthropic gem takes no proxy
# option (Net::HTTP reads only HTTP_PROXY, even for HTTPS), so Anthropic's own client goes
# direct.
module Ai::Transport::Http
  extend SslConfigurable

  OPENAI_BASE = "https://api.openai.com/v1".freeze
  OPENROUTER_BASE = "https://openrouter.ai/api/v1".freeze
  PROXY_VARIABLES = %w[HTTPS_PROXY https_proxy HTTP_PROXY http_proxy].freeze
  # The key RubyLLM gets for an endpoint without one; ProxyNetHttp sends no Authorization for it.
  NO_KEY = "sure-no-key".freeze

  class << self
    # The proxy URL for a request to `url`, or nil to go direct: HTTPS_PROXY, then HTTP_PROXY,
    # whatever the target's scheme, so a setup that sets only one still covers every call.
    # Loopback is never proxied, as Ruby's own lookup does; NO_PROXY matches a host exactly as
    # written, so `127.0.0.1` doesn't cover `localhost`, and `*` means every host, as curl reads it.
    # A leading dot is dropped, as curl does, so
    # `.agents.example.com` covers `agents.example.com` itself as well as its subdomains.
    def proxy_for(url, env: ENV)
      uri = parse(url)
      return if uri&.host.blank? || loopback?(uri.host)

      proxy = PROXY_VARIABLES.lazy.filter_map { env[_1].presence }.first
      return if proxy.nil?

      no_proxy = env["NO_PROXY"].presence || env["no_proxy"].presence
      no_proxy &&= no_proxy.split(",").map { _1.strip.delete_prefix(".") }.join(",")
      return if no_proxy && (no_proxy.strip == "*" || !URI::Generic.use_proxy?(uri.host, address(uri.host, no_proxy), uri.port, no_proxy))

      proxy
    end

    # The host's address, for NO_PROXY's IP and CIDR entries, as Ruby's own lookup resolves it
    # (URI#find_proxy). Names are resolved only when NO_PROXY has such an entry.
    def address(host, no_proxy)
      return host if ip?(host.delete("[]"))
      return host unless no_proxy.split(",").any? { ip?(_1.strip) }

      IPSocket.getaddress(host)
    rescue SocketError
      host
    end

    def ip?(value) = IPAddr.new(value).present? rescue false

    # The proxy for Net::HTTP.new, which takes host, port, user and password.
    def net_http_proxy(url, env: ENV)
      proxy = proxy_or_warn(url, env:)
      URI(proxy) if proxy
    end

    # The resolved proxy, or nil when it isn't a valid URL: an operator's typo is warned about
    # and treated as direct, not crashed on mid-call.
    def proxy_or_warn(url, env: ENV)
      proxy = proxy_for(url, env:)
      return if proxy.nil?

      URI.parse(proxy)
      proxy
    rescue URI::InvalidURIError
      Rails.logger.warn("[Ai::Transport::Http] Invalid proxy URL ignored")
      nil
    end

    # One base URL rule for every OpenAI-compatible server, matching ruby-openai's, so an
    # endpoint configured for ruby-openai keeps its URL. A path that ends in the API's version
    # (`/v1`, `/v1beta/openai`, Cloudflare Workers AI's `/ai/v1`) or has a `/v1` segment
    # (Cloudflare AI Gateway's `/v1/<account>/<gateway>/openai`) is used as given; any other gets
    # `/v1`. Another version earlier in the path is the service's, not the API's: Workers AI's
    # `/client/v4/accounts/x/ai` still needs `/v1`. A "v1" in the host (`v1-proxy.lan`) is not a
    # version. Agent URLs are stored whole, so a trailing `/chat/completions` goes. Only the path
    # changes: a query stays as written.
    def compatible_base(base_url)
      url = base_url.to_s.strip
      return OPENAI_BASE if url.blank?

      uri = URI.parse(url)
      path = uri.path.to_s.sub(%r{/+\z}, "").delete_suffix("/chat/completions")
      uri.path = path.match?(%r{/v\d+[a-z0-9]*(/openai)?\z|/v1/}i) ? path : "#{path}/v1"
      uri.to_s
    rescue URI::InvalidURIError
      url = url.chomp("/").delete_suffix("/chat/completions")
      url.include?("v1") ? url : "#{url}/v1"
    end

    # The base URL an endpoint's ruby-openai client uses, with the default filled in.
    def openai_base(endpoint) = compatible_base(endpoint.base_url.presence || (OPENROUTER_BASE if endpoint.preset == :openrouter))

    # Whether two URLs name the same server and path. Scheme and host ignore case and a trailing
    # slash doesn't count, but the path keeps its case: `/TeamA/v1` and `/teama/v1` differ.
    def same_url?(a, b)
      left, right = [ a, b ].map { parse(_1.to_s.strip.chomp("/")) }
      return false unless left&.host && right&.host

      [ left, right ].map { [ _1.scheme.downcase, _1.host.downcase, _1.port, _1.path ] }.uniq.one?
    end

    # Headers sent on every request. Values holding `{session_id}` are filled per chat request
    # (session_headers), so they're left out here.
    def headers(endpoint) = endpoint.extra_headers.reject { |_, value| value.to_s.include?("{session_id}") }

    # The endpoint's headers whose values hold {session_id}, filled with a chat's id, for that
    # chat's requests (OPENAI_EXTRA_HEADERS' session-valued headers).
    def session_headers(endpoint, session_id)
      endpoint.extra_headers.select { |_, value| value.to_s.include?("{session_id}") }
              .transform_values { |value| value.to_s.gsub("{session_id}") { session_id } }
    end

    # The ruby-openai client for an endpoint, for what RubyLLM doesn't do: vector stores and the
    # models list. Its base follows compatible_base, as RubyLLM's does, so the models list and the chat calls
    # it checks reach the same server; an OpenRouter endpoint without a URL is OpenRouter's.
    def openai_client(endpoint, timeout: endpoint.timeout_seconds)
      base = endpoint.base_url.presence || (OPENROUTER_BASE if endpoint.preset == :openrouter)
      # ruby-openai always sends `Bearer <token>`: for an endpoint without a key, ProxyNetHttp drops
      # it, as it does for RubyLLM.
      options = { access_token: endpoint.api_key.presence || NO_KEY, request_timeout: timeout }
      options[:uri_base] = compatible_base(base) if base
      static = headers(endpoint)
      options[:extra_headers] = static if static.any?
      configure = faraday_options(base || OPENAI_BASE)

      ::OpenAI::Client.new(**options) do |faraday|
        configure.call(faraday)
        faraday.adapter ProxyNetHttp
      end
    end

    # A plain Faraday connection for a request no client library makes (Anthropic's model lookup),
    # with the resolved proxy and TLS options.
    def faraday(url, timeout:)
      Faraday.new(request: { timeout:, open_timeout: timeout }, &faraday_options(url))
    end

    # A Faraday block for a client built elsewhere (ruby-openai): the resolved proxy, which
    # also stops Faraday's own ENV lookup when the resolver says direct, and TLS options.
    def faraday_options(url)
      proxy = proxy_or_warn(url)
      ssl = faraday_ssl_options

      lambda do |faraday|
        faraday.proxy = proxy
        faraday.ssl.update(ssl) if ssl.present?
      end
    end

    private
      def parse(url)
        URI(url.to_s)
      rescue URI::InvalidURIError
        nil
      end

      def loopback?(host)
        host = host.delete_prefix("[").delete_suffix("]")
        host.casecmp?("localhost") || IPAddr.new(host).loopback?
      rescue IPAddr::InvalidAddressError
        false
      end
  end

  # Net::HTTP with Sure's proxy decision on every request RubyLLM sends, since its config can't
  # force a direct connection; an invalid proxy URL is warned about and skipped. TLS options go
  # through the context's config.ssl. RubyLLM's file downloads skip adapters and use
  # config.http_proxy, which is set from the same resolver.
  #
  # It also drops the Authorization header RubyLLM builds from NO_KEY, the stand-in for an endpoint
  # without a key, since RubyLLM requires one: a server that checks the header rejects a fake one.
  #
  # Each connection reports to the request's cutoffs (Ai::Transport::Cutoff): its place at a
  # local host's gate, so an interactive request can interrupt it, and, with local chat first, its
  # chat turn, so a Stop or the deadline ends it while the model is silent. The connection error a shut connection raises
  # becomes Ai::Gate::Interrupted or RubyLLM's CancelledError; an error response, a timeout or a
  # refused connection stays itself.
  class ProxyNetHttp < Faraday::Adapter::NetHttp
    def call(env)
      env.request_headers.delete("Authorization") if env.request_headers["Authorization"] == "Bearer #{NO_KEY}"
      super
    rescue Faraday::ConnectionFailed, Faraday::SSLError
      raise Ai::Gate::Interrupted, "an interactive request needed the model host" if Ai::Gate.holder&.cut?
      raise RubyLLM::CancelledError, "the chat turn was stopped" if Ai::Transport::Cutoff.current&.cut?

      raise
    end

    def build_connection(env)
      proxy = Ai::Transport::Http.proxy_or_warn(env[:url].to_s)
      env[:request][:proxy] = proxy && Faraday::ProxyOptions.from(proxy)
      super
    end

    def net_http_connection(env) = Ai::Transport::Cutoff.watch(super)
  end
end
