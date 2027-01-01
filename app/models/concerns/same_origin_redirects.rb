# frozen_string_literal: true

# Keeps an HTTParty client's redirects on the origin (scheme, host and port) it called, or
# that host's own www: example.com may redirect to www.example.com, but not the other way.
# HTTParty resends custom headers wherever a redirect points, and the body too on a 307 or
# 308, so a redirect to another site would hand it the provider login. Such a redirect is
# not followed: the caller gets the 3xx response, without its body, and raises its usual
# error for it. Blocked and www redirects are recorded in the debug log.
#
# Include it after ProxiedHttparty:
#   include ProxiedHttparty
#   include SameOriginRedirects
module SameOriginRedirects
  extend ActiveSupport::Concern

  included do
    # The other way round, HTTParty's own build_request would win and nothing would be guarded.
    raise ArgumentError, "include ProxiedHttparty before SameOriginRedirects" unless singleton_class.include?(HTTParty::ClassMethods)
  end

  class_methods do
    def build_request(...)
      super.extend(RequestGuard).tap { |request| request.redirect_source = name }
    end
  end

  module RequestGuard
    attr_writer :redirect_source

    private
      # HTTParty asks this on every hop before it follows a redirect, twice per response, so
      # the answer is kept to log it once.
      def response_redirects?
        return false unless super
        return @follow_redirect if @checked_response.equal?(last_response)

        @checked_response = last_response
        @follow_redirect = follow_redirect?(last_response["location"])
        drop_body unless @follow_redirect
        @follow_redirect
      end

      # A redirect's body often repeats its Location, which can carry a token, and providers
      # put an unexpected response's body in their errors and logs.
      def drop_body
        last_response.delete("content-encoding")
        last_response.body = ""
      end

      def follow_redirect?(location)
        target = URI.join(last_uri.to_s, location)
        follow = same_site?(target)
        log_redirect(target, follow) unless follow && target.host.casecmp?(last_uri.host)
        follow
      rescue URI::Error
        log_redirect(nil, false)
        false
      end

      def same_site?(target)
        return false unless [ target.scheme, target.port ] == [ last_uri.scheme, last_uri.port ]

        host = last_uri.host.downcase
        return false unless [ host, "www.#{host}" ].include?(target.host&.downcase)

        # HTTParty 0.25 parses the resolved path again, and reads "//host/path" as another host.
        !target.path.start_with?("//")
      end

      # Origins only: the full Location can carry a token.
      def log_redirect(target, followed)
        entry = {
          category: "provider_sync",
          level: followed ? "info" : "warn",
          message: followed ? "Provider redirect to its own www followed" : "Provider redirect blocked",
          source: @redirect_source || "SameOriginRedirects",
          # Provider::Redbark::V2 logs as "redbark", like the rest of that provider.
          provider_key: @redirect_source&.split("::")&.second&.underscore,
          metadata: { status: last_response.code, from: origin(last_uri), to: target ? origin(target) : "invalid address" }
        }
        DebugLogEntry.capture(**entry)
        # Token refreshes run inside a row lock, and the error a blocked one raises rolls it back.
        DebugLogEntry.current_transaction.after_rollback { DebugLogEntry.capture(**entry) }
      end

      def origin(uri) = "#{uri.scheme}://#{uri.host}:#{uri.port}"
  end
end
