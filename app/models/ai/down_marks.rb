# Down marks: the smallest thing an error proves broken is skipped for 60 seconds,
# so the next call doesn't wait for the same timeout. Kept in Ai::SharedState, so the web and
# every worker see them on every install. When it can't be read, nothing counts as down.
#
# - The server (host and port) when no response came back, or a local endpoint timed out or
#   failed as a whole: every endpoint row on it is skipped.
# - The key on Unauthorized or NoCredit: that endpoint row.
# - The model on that key otherwise: a gateway's 503 or 429 usually belongs to one upstream model.
#
# Escalation (InvalidOutput, ContextTooLong) marks nothing: the endpoint is fine.
module Ai::DownMarks
  TTL = 60.seconds
  FAILOVER = [ Ai::Error::Timeout, Ai::Error::Upstream, Ai::Error::RateLimited, Ai::Error::Unreachable,
               Ai::Error::Unauthorized, Ai::Error::NoCredit, Ai::Error::ModelMissing ].freeze
  # Failovers that pass on their own; the others (a bad key, no credit, a missing model) need a fix.
  PASSING = [ Ai::Error::Timeout, Ai::Error::Upstream, Ai::Error::RateLimited, Ai::Error::Unreachable ].freeze

  # What is marked down (:server, :key or :model) and the error that marked it, by its class name.
  Mark = Data.define(:scope, :error) do
    def passing? = PASSING.any? { _1.name.demodulize == error }
  end

  # For a diagnostic (Ai::Health::Probe): neither reads nor writes production's marks.
  module Ignored
    module_function

    def state(_route) = :up
    def down?(_route) = false
    def mark(_route, _error) = nil
  end

  module_function

  def mark(route, error)
    Ai::SharedState.write(key_for(route, error), error.class.name.demodulize, expires_in: TTL)
  rescue StandardError => failure
    unreadable(failure)
  end

  # :up, :passing (down for a failure that passes on its own: a timeout, an outage) or :failing
  # (down for one that needs a fix). One read of the marks, so whether a route is skipped and why
  # can't disagree when a mark expires in between.
  def state(route)
    marks = on(route)
    return :up if marks.empty?

    marks.all?(&:passing?) ? :passing : :failing
  end

  # The marks on one route (Mark), none when it's up.
  def on(route) = on_all([ route ]).fetch(route)

  # { route => its marks }, in one read, for a page that shows many routes.
  def on_all(routes)
    keys = routes.index_with { { server: server_key(_1.endpoint), key: key_key(_1.endpoint), model: model_key(_1) } }
    errors = read_many(keys.values.flat_map(&:values).uniq)
    keys.transform_values { |scopes| scopes.filter_map { |scope, key| Mark.new(scope:, error: errors[key]) if errors[key] } }
  end

  def down?(route) = state(route) != :up

  # Whether the endpoint's key (or its lack of one) is marked down: a 401 or 402 on it.
  def key_down?(endpoint) = read_many([ key_key(endpoint) ]).any?

  def key_for(route, error)
    case error
    when Ai::Error::Unreachable then server_key(route.endpoint)
    when Ai::Error::Timeout, Ai::Error::Upstream then route.endpoint.local? ? server_key(route.endpoint) : model_key(route)
    when Ai::Error::Unauthorized, Ai::Error::NoCredit then key_key(route.endpoint)
    else model_key(route)
    end
  end

  # Host and port: a chat server can be down while the embedding server on the same host is up.
  def server_key(endpoint)
    uri = URI.parse(endpoint.base_url.to_s)
    "ai/down/server/#{uri.host ? "#{uri.host}:#{uri.port}" : endpoint.name}"
  rescue URI::InvalidURIError
    "ai/down/server/#{endpoint.name}"
  end

  # A short digest of the server, the key and static headers (a gateway may authenticate by either),
  # so a replaced credential isn't skipped for the old one's mark, and another server that shares
  # the endpoint's name and key (an eval run's) isn't skipped for this one's.
  def key_key(endpoint) = "ai/down/key/#{credential(endpoint)}"

  # The model on that credential, so a replaced key isn't skipped for the old one's 429 either.
  def model_key(route) = "ai/down/model/#{credential(route.endpoint)}/#{route.model.name}"

  def credential(endpoint)
    digest = Digest::SHA256.hexdigest([ endpoint.base_url.to_s.chomp("/"), endpoint.api_key.to_s, endpoint.extra_headers.sort ].to_json).first(12)
    "#{endpoint.name}/#{digest}"
  end

  def read_many(keys)
    Ai::SharedState.read_many(keys)
  rescue StandardError => failure
    unreadable(failure)
    {}
  end

  def unreadable(failure)
    Rails.logger.warn("[Ai::DownMarks] the shared state can't be reached: #{failure.class}")
    nil
  end
end
