# frozen_string_literal: true

# Keeps an HTTParty client's redirects on the origin (scheme, host and port) it called, or
# that host's own www: example.com may redirect to www.example.com, but not the other way.
# HTTParty resends custom headers wherever a redirect points, and the body too on a 307 or
# 308, so a redirect to another site would hand it the provider login. Such a redirect is
# not followed: the caller gets the 3xx response and raises its usual error for it.
#
# Include it after HTTParty:
#   include HTTParty
#   include SameOriginRedirects
module SameOriginRedirects
  extend ActiveSupport::Concern

  included do
    # The other way round, HTTParty's own build_request would win and nothing would be guarded.
    raise ArgumentError, "include HTTParty before SameOriginRedirects" unless singleton_class.include?(HTTParty::ClassMethods)
  end

  class_methods do
    def build_request(...)
      super.extend(RequestGuard)
    end
  end

  module RequestGuard
    private
      # HTTParty asks this before it follows a redirect, on every hop.
      def response_redirects?
        super && same_site?(last_response["location"])
      end

      def same_site?(location)
        target = URI.join(last_uri.to_s, location)
        return false unless [ target.scheme, target.port ] == [ last_uri.scheme, last_uri.port ]

        host = last_uri.host.downcase
        return false unless [ host, "www.#{host}" ].include?(target.host&.downcase)

        # HTTParty 0.25 parses the resolved path again, and reads "//host/path" as another host.
        !target.path.start_with?("//")
      rescue URI::Error
        false
      end
  end
end
