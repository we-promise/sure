# frozen_string_literal: true

# Keeps an HTTParty client's redirects on the origin (scheme, host and port) it called.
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
        super && same_origin?(last_response["location"])
      end

      def same_origin?(location)
        target = URI.join(last_uri.to_s, location)
        [ target.scheme, target.host&.downcase, target.port ] == [ last_uri.scheme, last_uri.host&.downcase, last_uri.port ]
      rescue URI::Error
        false
      end
  end
end
