# Resolves a URL's host once, checks every returned address against a caller-
# supplied policy, and pins Net::HTTP#ipaddr to a checked address with
# redirects disabled.
#
# TLS (SNI, certificate verification) and the Host header still use the
# original hostname, while DNS rebinding cannot swap in a disallowed address
# between the check and the connect.
#
# Proxy behavior:
# - HTTPS requests keep any configured HTTPS_PROXY (Net::HTTP sends
#   `CONNECT <pinned_ip>:<port>` through the proxy while still validating TLS
#   against the original hostname).
# - Plain HTTP requests set `http_proxyaddr: nil` because an HTTP proxy would
#   re-resolve the hostname itself.
module PinnedHttp
  class Error < StandardError; end
  class InvalidUrlError < Error; end
  class DisallowedAddressError < Error; end
  class UnresolvableHostError < Error; end
  class ResponseTooLargeError < Error; end

  Response = Data.define(:code, :headers, :body)

  # Connects to the pre-checked IP address instead of resolving the host a
  # second time. TLS (SNI, certificate) and the Host header still use the
  # hostname.
  class ConnectionAdapter < HTTParty::ConnectionAdapter
    def connection
      http = super
      pinned_address = options.dig(:connection_adapter_options, :ipaddr)
      http.ipaddr = pinned_address if pinned_address
      http
    end
  end

  # Default HTTParty client used by PinnedHttp.get; inherits centralized SSL
  # settings (SSL_CA_FILE / SSL_VERIFY).
  class Client
    include HTTParty
    extend SslConfigurable

    default_options.merge!(httparty_ssl_options)
  end

  CONNECTION_ERRORS = [
    SocketError,
    Net::OpenTimeout,
    Net::ReadTimeout,
    Errno::ECONNRESET,
    Errno::ECONNREFUSED,
    Errno::ETIMEDOUT,
    Errno::EHOSTUNREACH,
    Errno::ENETUNREACH,
    EOFError
  ].freeze

  module_function

  # Uses the system resolver, like the HTTP request itself (mDNS, hosts file).
  def resolve_addresses(host)
    Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
  end

  def ip_literal_addresses(host)
    IPAddr.new(host)
    [ host ]
  rescue IPAddr::InvalidAddressError
    []
  end

  def normalize_address(address)
    ip = IPAddr.new(address)
    ip.ipv4_mapped? ? ip.native.to_s : address
  end

  # Validates +url+ and returns checked, normalized addresses (IPv4 first).
  #
  # - +schemes+: allowed URL schemes (default %w[https])
  # - +resolve+: when false, only IP literal hosts are checked (no DNS lookup)
  # - +resolver+: callable(host) -> Array<String> (defaults to #resolve_addresses)
  # - +allow_address+: callable(address) -> Boolean (defaults to NetworkAddress.public?)
  def checked_addresses(url, schemes: %w[https], resolve: true, resolver: nil, allow_address: nil)
    uri = URI.parse(url.to_s)
    unless uri.is_a?(URI::HTTP) && uri.host.present? && schemes.include?(uri.scheme)
      raise InvalidUrlError, "URL must use #{schemes.join(' or ')}"
    end

    addresses = if resolve
      resolver ? resolver.call(uri.hostname) : resolve_addresses(uri.hostname)
    else
      ip_literal_addresses(uri.hostname)
    end
    raise UnresolvableHostError, "Host could not be resolved" if resolve && addresses.empty?

    policy = allow_address || NetworkAddress.method(:public?)
    if addresses.any? { |address| !policy.call(address) }
      raise DisallowedAddressError, "URL points to a disallowed network address"
    end

    # IPv4-mapped IPv6 addresses connect as plain IPv4. Prefer IPv4: many
    # self-hosted Docker setups have no IPv6 route.
    addresses.map { |address| normalize_address(address) }.uniq
      .sort_by.with_index { |address, index| [ IPAddr.new(address).ipv4? ? 0 : 1, index ] }
  rescue URI::InvalidURIError
    raise InvalidUrlError, "URL is invalid"
  rescue SocketError => e
    raise UnresolvableHostError, e.message
  end

  # Builds HTTParty request options pinned to a single checked +address+.
  def request_options(url, address:, **extra)
    uri = URI.parse(url.to_s)
    options = {
      follow_redirects: false,
      connection_adapter: ConnectionAdapter,
      connection_adapter_options: { ipaddr: address }
    }.merge(extra)

    if uri.scheme == "http"
      options[:http_proxyaddr] = nil
    elsif uri.scheme == "https" && !options.key?(:http_proxyaddr) && (proxy = uri.find_proxy)
      # Net::HTTP's :ENV proxy lookup builds a URI::HTTP and ignores HTTPS_PROXY,
      # so resolve HTTPS_PROXY (and NO_PROXY) explicitly via URI::HTTPS#find_proxy.
      options[:http_proxyaddr] = proxy.hostname
      options[:http_proxyport] = proxy.port
      options[:http_proxyuser] = URI.decode_www_form_component(proxy.user) if proxy.user
      options[:http_proxypass] = URI.decode_www_form_component(proxy.password) if proxy.password
    end

    options
  end

  # Performs a pinned GET request, trying each checked address in turn on
  # transient connection errors, enforcing an overall monotonic +timeout+
  # deadline across retries/streaming, and enforcing an optional +max_bytes+ cap.
  def get(url, schemes: %w[https], allow_address: nil, resolver: nil, timeout: 5, headers: {}, max_bytes: nil, client: Client)
    addresses = checked_addresses(url, schemes: schemes, resolver: resolver, allow_address: allow_address)
    deadline = timeout ? monotonic_time + timeout : nil
    last_error = nil

    addresses.each do |address|
      remaining = remaining_timeout(deadline)
      if remaining && remaining <= 0
        last_error ||= Net::ReadTimeout.new("Request exceeded timeout")
        break
      end

      options = request_options(url, address: address, timeout: remaining, headers: headers)
      return perform_get(client, url, options, max_bytes: max_bytes, deadline: deadline)
    rescue *CONNECTION_ERRORS => e
      last_error = e
    end

    raise last_error
  end

  def perform_get(client, url, options, max_bytes:, deadline: nil)
    if max_bytes || deadline
      body = +""
      response = client.get(url, **options, stream_body: true) do |fragment|
        raise Net::ReadTimeout, "Request exceeded timeout" if deadline && monotonic_time > deadline

        body << fragment.to_s
        raise ResponseTooLargeError, "Response exceeded #{max_bytes} bytes" if max_bytes && body.bytesize > max_bytes
      end
      actual_body = body.empty? ? response.body.to_s : body
      raise ResponseTooLargeError, "Response exceeded #{max_bytes} bytes" if max_bytes && actual_body.bytesize > max_bytes

      Response.new(code: response.code, headers: response.headers || {}, body: actual_body)
    else
      response = client.get(url, **options)
      Response.new(code: response.code, headers: response.headers || {}, body: response.body.to_s)
    end
  end
  private_class_method :perform_get

  def remaining_timeout(deadline)
    return nil unless deadline

    deadline - monotonic_time
  end
  private_class_method :remaining_timeout

  def monotonic_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
  private_class_method :monotonic_time
end
