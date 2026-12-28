require "active_support/core_ext/integer/time"

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # Code is not reloaded between requests.
  config.enable_reloading = false

  # Eager load code on boot. This eager loads most of Rails and
  # your application in memory, allowing both threaded web servers
  # and those relying on copy on write to perform better.
  # Rake tasks automatically ignore this option for performance.
  config.eager_load = true

  # Full error reports are disabled and caching is turned on.
  config.consider_all_requests_local = false
  config.action_controller.perform_caching = true

  # Ensures that a master key has been made available in ENV["RAILS_MASTER_KEY"], config/master.key, or an environment
  # key such as config/credentials/production.key. This key is used to decrypt credentials (and other encrypted files).
  # config.require_master_key = true

  # Disable serving static files from `public/`, relying on NGINX/Apache to do so instead.
  # config.public_file_server.enabled = false

  # Enable serving of images, stylesheets, and JavaScripts from an asset server.
  # config.asset_host = "http://assets.example.com"

  # Specifies the header that your server uses for sending files.
  # config.action_dispatch.x_sendfile_header = "X-Sendfile" # for Apache
  # config.action_dispatch.x_sendfile_header = "X-Accel-Redirect" # for NGINX

  # Store uploaded files on the local file system (see config/storage.yml for options).
  config.active_storage.service = ENV.fetch("ACTIVE_STORAGE_SERVICE", "local").to_sym

  # Set Active Storage URL expiration time to 7 days
  config.active_storage.urls_expire_in = 7.days

  # Mount Action Cable outside main process or domain.
  # config.action_cable.mount_path = nil
  # config.action_cable.url = "wss://example.com/cable"
  # config.action_cable.allowed_request_origins = [ "http://example.com", /http:\/\/example.*/ ]

  # Force all access to the app over SSL, use Strict-Transport-Security, and use secure cookies.
  config.force_ssl = ActiveModel::Type::Boolean.new.cast(ENV.fetch("RAILS_FORCE_SSL", true))

  # Assume all access to the app is happening through a SSL-terminating reverse proxy.
  # Can be used together with config.force_ssl for Strict-Transport-Security and secure cookies.
  config.assume_ssl = ActiveModel::Type::Boolean.new.cast(ENV.fetch("RAILS_ASSUME_SSL", true))

  # Log to Logtail if API key is present, otherwise log to STDOUT
  base_logger = if ENV["LOGTAIL_API_KEY"].present? && ENV["LOGTAIL_INGESTING_HOST"].present?
    Logtail::Logger.create_default_logger(
      ENV["LOGTAIL_API_KEY"],
      ingesting_host: ENV["LOGTAIL_INGESTING_HOST"]
    )
  else
    ActiveSupport::Logger.new(STDOUT)
      .tap { |logger| logger.formatter = ::Logger::Formatter.new }
  end

  config.logger = ActiveSupport::TaggedLogging.new(base_logger)

  # Prepend all log lines with the following tags.
  config.log_tags = [ :request_id ]

  # "info" includes generic and useful information about system operation, but avoids logging too much
  # information to avoid inadvertent exposure of personally identifiable information (PII). If you
  # want to log everything, set the level to "debug".
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  if ENV["REDIS_URL"].present?
    # Required explicitly, as lib/allowed_hosts is below: the autoloader is not
    # set up yet.
    require_relative "../../lib/cache_store_options"
    config.cache_store = :redis_cache_store, CacheStoreOptions.build

    if (rejected_expiry = CacheStoreOptions.rejected_expiry)
      config.after_initialize do
        Rails.logger.warn("Ignoring CACHE_DEFAULT_EXPIRY_DAYS=#{rejected_expiry.inspect}: it must be a whole number above 0. Using #{CacheStoreOptions::DEFAULT_EXPIRY_DAYS}.")
      end
    end
  end

  config.action_mailer.perform_caching = false
  config.action_mailer.deliver_later_queue_name = :high_priority
  # Email is sent outside any request, so its links take their scheme from
  # APP_PROTOCOL or the SSL settings above. Required explicitly, as
  # lib/allowed_hosts is below: the autoloader is not set up yet.
  require_relative "../../lib/mailer_url_options"
  config.action_mailer.default_url_options = MailerUrlOptions.build(config)
  config.action_mailer.delivery_method = :smtp
  config.action_mailer.smtp_settings = {
    address:             ENV["SMTP_ADDRESS"],
    port:                ENV["SMTP_PORT"],
    user_name:           ENV["SMTP_USERNAME"],
    password:            ENV["SMTP_PASSWORD"],
    tls:                 ENV["SMTP_TLS_ENABLED"] == "true",
    openssl_verify_mode: ENV["SMTP_TLS_SKIP_VERIFY"] == "true" ? OpenSSL::SSL::VERIFY_NONE : OpenSSL::SSL::VERIFY_PEER,
    ca_file:             ENV["SSL_CA_FILE"]
  }

  # Ignore bad email addresses and do not raise email delivery errors.
  # Set this to true and configure the email server for immediate delivery to raise delivery errors.
  # config.action_mailer.raise_delivery_errors = false

  # Enable locale fallbacks for I18n (makes lookups for any locale fall back to
  # the I18n.default_locale when a translation cannot be found).
  config.i18n.fallbacks = true

  # Don't log any deprecations.
  config.active_support.report_deprecations = false

  # Do not dump schema after migrations.
  config.active_record.dump_schema_after_migration = false

  # DNS rebinding protection. Set ALLOWED_HOSTS to turn it on; APP_DOMAIN then
  # joins the list. APP_DOMAIN alone does not turn it on, since operators set it
  # for mail. Left off, the app answers to any Host, which is how it behaved
  # before, so an upgrade cannot lock an operator out of an instance they reach
  # by LAN address, Tailscale name, tunnel or Pipelock.
  #
  # Turned on, any Host outside the list gets a 403, so every name the app is
  # reached by belongs in ALLOWED_HOSTS.
  # Required explicitly: this file is evaluated while the environment is being
  # configured, before the autoloader is set up, so a bare constant reference
  # here raises NameError and the app never boots.
  require_relative "../../lib/allowed_hosts"
  allowed_hosts = AllowedHosts.list
  rejected_hosts = AllowedHosts.rejected

  if rejected_hosts.any?
    config.after_initialize do
      Rails.logger.warn("[SECURITY] Ignoring host entries that are not a single host: #{rejected_hosts.join(', ')}. Wildcards are not accepted; list each host.")
    end
  end

  if allowed_hosts.any?
    config.hosts = allowed_hosts
    config.host_authorization = AllowedHosts.host_authorization
  else
    AllowedHosts.warn_unprotected_on_server_boot(self)
  end

  # set REDIS_URL for Sidekiq to use Redis
  config.active_job.queue_adapter = :sidekiq
end
