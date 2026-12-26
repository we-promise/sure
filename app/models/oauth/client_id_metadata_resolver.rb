require "digest"

# Fetches, validates, and caches OAuth Client ID Metadata Documents (CIMD,
# draft-ietf-oauth-client-id-metadata-document) for public MCP clients.
#
# Outbound fetches run through PinnedHttp with the strict NetworkAddress.public?
# policy, no redirects, a 5s timeout, and a 64KB response cap. Metadata checks
# delegate to Oauth::ClientMetadataValidator so CIMD and DCR enforce the same
# redirect URI and client name rules, plus CIMD-only public-client checks.
module Oauth::ClientIdMetadataResolver
  class Error < StandardError
    attr_reader :code

    def initialize(message, code = :fetch_failed)
      super(message)
      @code = code
    end
  end

  Metadata = Data.define(:client_id, :client_name, :display_name, :redirect_uris, :host)

  FETCH_TIMEOUT = 5
  MAX_RESPONSE_BYTES = 64 * 1024
  MAX_CLIENT_ID_LENGTH = 2048
  DEFAULT_CACHE_TTL = 1.hour
  MIN_CACHE_TTL = 5.minutes
  MAX_CACHE_TTL = 24.hours
  ERROR_CACHE_TTL = 1.minute
  CACHE_KEY_PREFIX = "oauth:cimd:"

  module_function

  def cimd_client_id?(client_id)
    client_id.is_a?(String) && client_id.valid_encoding? && client_id.start_with?("https://")
  end

  # Validates that +client_id+ is a well-formed HTTPS URL with a non-root path,
  # no userinfo, no fragment, and no dot segments (RFC 3986 / CIMD section 3).
  def valid_client_id_url?(client_id)
    return false unless cimd_client_id?(client_id)
    return false if client_id.bytesize > MAX_CLIENT_ID_LENGTH
    return false unless client_id == client_id.strip
    return false if client_id.match?(/[[:cntrl:]]/)

    authority = client_id.delete_prefix("https://").split(%r{[/?#]}, 2).first
    return false if authority.blank? || authority.include?("@")

    uri = URI.parse(client_id)
    return false unless uri.is_a?(URI::HTTPS)
    return false if uri.host.blank? || !uri.userinfo.nil? || !uri.fragment.nil?
    return false if uri.path.blank? || uri.path == "/"
    return false if dot_segment_path?(uri.path)

    true
  rescue URI::Error
    false
  end

  # Resolves a CIMD +client_id+ URL into validated Metadata.
  #
  # Valid documents are cached for 1 hour by default (or Cache-Control max-age
  # clamped between 5 minutes and 24 hours). Failed fetches and invalid documents
  # are cached briefly (1 minute) so repeated requests do not hammer the host.
  def resolve(client_id, cache: Rails.cache, fetcher: PinnedHttp)
    unless valid_client_id_url?(client_id)
      raise Error.new("Invalid CIMD client_id URL", :invalid_client_id)
    end

    key = cache_key(client_id)
    if (cached = cache.read(key)).is_a?(Hash)
      return metadata_from_cache(cached) if cached[:status] == "ok"

      raise Error.new(cached[:message].to_s, cached[:code].to_sym)
    end

    begin
      response = fetch_document(client_id, fetcher: fetcher)
      metadata = parse_and_validate(client_id, response)
    rescue Error => e
      cache.write(
        key,
        { status: "error", code: e.code.to_s, message: e.message },
        expires_in: ERROR_CACHE_TTL
      )
      raise
    end

    unless cache_no_store?(response.headers)
      cache.write(
        key,
        {
          status: "ok",
          client_id: metadata.client_id,
          client_name: metadata.client_name,
          display_name: metadata.display_name,
          redirect_uris: metadata.redirect_uris,
          host: metadata.host
        },
        expires_in: cache_ttl_for(response.headers)
      )
    end

    metadata
  end

  def fetch_document(client_id, fetcher:)
    response = fetcher.get(
      client_id,
      schemes: %w[https],
      allow_address: NetworkAddress.method(:public?),
      timeout: FETCH_TIMEOUT,
      headers: { "Accept" => "application/json" },
      max_bytes: MAX_RESPONSE_BYTES
    )

    unless response.code == 200
      raise Error.new("Client metadata endpoint returned HTTP #{response.code}", :fetch_failed)
    end

    unless json_content_type?(response.headers)
      raise Error.new("Client metadata response must have application/json content type", :invalid_content_type)
    end

    response
  rescue PinnedHttp::DisallowedAddressError
    raise Error.new("Client metadata URL points to a disallowed address", :disallowed_address)
  rescue PinnedHttp::ResponseTooLargeError
    raise Error.new("Client metadata document exceeds size limit", :response_too_large)
  rescue PinnedHttp::InvalidUrlError
    raise Error.new("Invalid CIMD client_id URL", :invalid_client_id)
  rescue PinnedHttp::UnresolvableHostError, *PinnedHttp::CONNECTION_ERRORS, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError, Zlib::Error, HTTParty::Error
    raise Error.new("Failed to fetch client metadata document", :fetch_failed)
  end
  private_class_method :fetch_document

  def parse_and_validate(client_id, response)
    doc = JSON.parse(response.body)
    raise Error.new("Client metadata document must be a JSON object", :invalid_json) unless doc.is_a?(Hash)

    unless doc["client_id"] == client_id
      raise Error.new("client_id in metadata document does not match URL", :client_id_mismatch)
    end

    if doc.key?("client_secret")
      raise Error.new("CIMD clients must not declare a client_secret", :client_secret_forbidden)
    end

    auth_method = doc["token_endpoint_auth_method"]
    unless auth_method.nil? || auth_method == "none"
      raise Error.new("CIMD clients must use token_endpoint_auth_method 'none'", :invalid_token_endpoint_auth_method)
    end

    # Unlike DCR, CIMD requires redirect_uris to be a JSON array of strings.
    raw_redirect_uris = doc["redirect_uris"]
    unless raw_redirect_uris.is_a?(Array) && raw_redirect_uris.all? { |uri| uri.is_a?(String) }
      raise Error.new("redirect_uris must be an array of strings", :invalid_redirect_uris)
    end

    raw_client_name = doc["client_name"]
    if !raw_client_name.nil? && !raw_client_name.is_a?(String)
      raise Error.new("client_name must be a string", :invalid_client_name)
    end

    declared_name = raw_client_name&.strip.presence
    if (error = Oauth::ClientMetadataValidator.error_for(redirect_uris: raw_redirect_uris, client_name: declared_name))
      raise Error.new("Invalid client metadata: #{error}", error)
    end

    redirect_uris = Oauth::ClientMetadataValidator.normalize_redirect_uris(raw_redirect_uris)
    host = URI.parse(client_id).host.downcase
    display_name = format_display_name(declared_name, host)

    # logo_uri is intentionally ignored — never fetched or stored.
    Metadata.new(
      client_id: client_id,
      client_name: declared_name || host,
      display_name: display_name,
      redirect_uris: redirect_uris,
      host: host
    )
  rescue JSON::ParserError
    raise Error.new("Client metadata document is not valid JSON", :invalid_json)
  end
  private_class_method :parse_and_validate

  def dot_segment_path?(path)
    path.split("/").any? do |segment|
      decoded = segment.downcase.gsub("%2e", ".")
      decoded == "." || decoded == ".."
    end
  end
  private_class_method :dot_segment_path?

  def json_content_type?(headers)
    content_type = header_value(headers, "content-type")
    media_type = content_type.to_s.split(";").first.to_s.strip.downcase
    media_type == "application/json"
  end
  private_class_method :json_content_type?

  def cache_control_directives(headers)
    header_value(headers, "cache-control").to_s.split(",").map(&:strip).reject(&:empty?)
  end
  private_class_method :cache_control_directives

  def cache_no_store?(headers)
    cache_control_directives(headers).any? { |directive| directive.downcase == "no-store" }
  end
  private_class_method :cache_no_store?

  def cache_ttl_for(headers)
    cache_control_directives(headers).each do |directive|
      if (match = directive.match(/\Amax-age\s*=\s*(\d+)\z/i))
        return match[1].to_i.seconds.clamp(MIN_CACHE_TTL, MAX_CACHE_TTL)
      end
    end

    DEFAULT_CACHE_TTL
  end
  private_class_method :cache_ttl_for

  def header_value(headers, name)
    return nil unless headers.respond_to?(:each)

    target = name.downcase
    headers.each do |key, value|
      return Array(value).first if key.to_s.downcase == target
    end
    nil
  end
  private_class_method :header_value

  def format_display_name(declared_name, host)
    return host if declared_name.blank?
    return declared_name if declared_name.downcase == host || declared_name.downcase.end_with?("(#{host})")

    "#{declared_name} (#{host})"
  end
  private_class_method :format_display_name

  def cache_key(client_id)
    "#{CACHE_KEY_PREFIX}#{Digest::SHA256.hexdigest(client_id)}"
  end
  private_class_method :cache_key

  def metadata_from_cache(cached)
    Metadata.new(
      client_id: cached[:client_id],
      client_name: cached[:client_name],
      display_name: cached[:display_name],
      redirect_uris: cached[:redirect_uris],
      host: cached[:host]
    )
  end
  private_class_method :metadata_from_cache
end
