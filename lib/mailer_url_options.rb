# frozen_string_literal: true

# The options mailers build their links with.
#
# Email is sent from background jobs, outside any request, so its links cannot
# take the scheme from the request the way pages do, and RAILS_ASSUME_SSL,
# which only changes how incoming requests are read, does not reach them.
# Without a protocol Rails builds http:// links, which a proxy that serves only
# HTTPS, such as Tailscale Serve, does not answer.
#
# APP_PROTOCOL sets the scheme. Without it, links use https when the app is
# configured as served over SSL (RAILS_FORCE_SSL or RAILS_ASSUME_SSL), the
# same guess CorsOrigins makes for the APP_DOMAIN origin. Otherwise no
# protocol is set, so Rails keeps building http:// links, or uses the scheme
# of an APP_DOMAIN written as a full URL.
#
# APP_DOMAIN stays the bare host: it is also read by AllowedHosts and
# CorsOrigins.
module MailerUrlOptions
  module_function

  PROTOCOLS = %w[http https].freeze

  def build(config)
    options = { host: ENV["APP_DOMAIN"].presence }
    protocol = protocol(config)
    options[:protocol] = protocol if protocol
    options
  end

  # A value that is neither http nor https, such as a typo, is ignored rather
  # than failing the boot, and the SSL settings decide instead.
  def protocol(config)
    explicit = ENV["APP_PROTOCOL"].to_s.strip.downcase.delete_suffix("://")
    return explicit if PROTOCOLS.include?(explicit)

    "https" if config.force_ssl || config.assume_ssl
  end
end
