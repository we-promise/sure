# Dynamic settings the user can change within the app (helpful for self-hosting)
class Setting < RailsSettings::Base
  class ValidationError < StandardError; end

  cache_prefix { "v1" }

  # Compose files pass unset variables through as "", which `to_i` would turn
  # into 0 and show in number fields whose minimum is above 0.
  def self.integer_from_env(name)
    ENV[name].to_s.strip.presence&.to_i
  end

  # Third-party API keys
  field :twelve_data_api_key, type: :string, default: ENV["TWELVE_DATA_API_KEY"]
  field :openai_access_token, type: :string, default: ENV["OPENAI_ACCESS_TOKEN"]
  field :openai_uri_base, type: :string, default: ENV["OPENAI_URI_BASE"]
  field :openai_model, type: :string, default: ENV["OPENAI_MODEL"]
  field :openai_json_mode, type: :string, default: ENV["LLM_JSON_MODE"]
  field :openai_request_timeout, type: :integer, default: integer_from_env("OPENAI_REQUEST_TIMEOUT")
  field :anthropic_access_token, type: :string, default: ENV["ANTHROPIC_ACCESS_TOKEN"].presence || ENV["ANTHROPIC_API_KEY"].presence
  field :anthropic_model, type: :string, default: ENV["ANTHROPIC_MODEL"]
  field :anthropic_base_url, type: :string, default: ENV["ANTHROPIC_BASE_URL"]
  field :llm_provider, type: :string, default: ENV.fetch("LLM_PROVIDER", "openai")

  # Jev (TypeSafe), a decision model, not an LLM: TypeSafe's own endpoint or a
  # TypeSafe-style server at …/v1/systemone (Ai::LegacyEnvConfig::Jev).
  # Deliberately no OPENROUTER_API_KEY fallback: an operator holding that key
  # for an unrelated purpose should not silently enable Jev.
  field :jev_api_key, type: :string, default: ENV["JEV_API_KEY"]
  field :jev_endpoint, type: :string, default: ENV["JEV_ENDPOINT"]
  field :jev_model, type: :string, default: ENV["JEV_MODEL"]
  # Which model categorizes every family's transactions: "llm" (the default) or "jev".
  # CATEGORIZATION_PROVIDER overrides it (Ai::LegacyEnvConfig.categorization_provider).
  field :categorization_provider, type: :string, default: nil

  # LLM token budget (applies to every outbound LLM call: chat, auto-categorize,
  # merchant detection, enhance-merchants, PDF processing). Defaults track
  # Ollama's historical 2048-token baseline so local small-context models work
  # out of the box. ENV overrides Setting at read time in Provider::Openai.
  field :llm_context_window, type: :integer, default: integer_from_env("LLM_CONTEXT_WINDOW")
  field :llm_max_response_tokens, type: :integer, default: integer_from_env("LLM_MAX_RESPONSE_TOKENS")
  field :llm_max_items_per_call, type: :integer, default: integer_from_env("LLM_MAX_ITEMS_PER_CALL")

  # How long one chat turn may take before it stops and says so. Self-hosted
  # users running local models on slow hardware need this well above the 90s
  # default. Ai::Config#response_timeout reads the saved value; the deprecated ENV path loads
  # AI_RESPONSE_TIMEOUT into it (Ai::LegacyEnvConfig.chat_turn_seconds).
  field :ai_response_timeout, type: :integer, default: integer_from_env("AI_RESPONSE_TIMEOUT")
  # Per-request bound for the admin "Run checks" AI probes on System Health.
  # The PDF probes do a full extraction round trip, which cloud models often
  # can't finish inside the 5s default. Read via `AiHealth::Probe.timeout`,
  # which applies ENV > Setting > default precedence.
  field :ai_health_probe_timeout, type: :integer
  # On, for one household on a local model with one worker process: the AI queues are taken in
  # lane order (Ai::LaneFetch), and each local model host has a gate where waiting requests go
  # first and interrupt background work (Ai::Sequencer.gate_for). Off, the default: prompt and
  # background work take turns, and a local server queues requests itself.
  field :ai_local_chat_first, type: :boolean, default: false
  # Chats nobody has written in for this many days are deleted each night (ChatCleanerJob).
  # 0, the default, keeps every chat.
  CHAT_RETENTION_DAYS_RANGE = 0..36_500
  field :chat_retention_days, type: :integer, default: 0
  # The instance's AI configuration beyond the ai_* tables (docs/llm-guides/ai-pipeline.md), written
  # by Ai::ConfigLoader: where it came from (ui, config_file or legacy_env), the digest of what it
  # loaded, the store documents go to (openai, pgvector or qdrant; nil without an `embed` route),
  # and the bound on a chat turn's rounds of tool calls.
  field :ai_config_source, type: :string, default: "ui"
  field :ai_config_digest, type: :string
  # The deprecated AI variables the AI worker loaded, by name, so the web knows them.
  field :ai_legacy_env_variables, type: :array, default: []
  field :vector_store_backend, type: :string
  field :ai_max_tool_rounds, type: :integer, default: 8
  # The RubyLLM version whose model registry is in ruby_llm_models (Ai::ModelRegistry).
  field :ruby_llm_registry_version, type: :string
  field :external_assistant_url, type: :string
  field :external_assistant_token, type: :string
  field :external_assistant_model, type: :string
  field :external_assistant_agent_id, type: :string
  field :brand_fetch_client_id, type: :string, default: ENV["BRAND_FETCH_CLIENT_ID"]
  field :brand_fetch_high_res_logos, type: :boolean, default: ENV.fetch("BRAND_FETCH_HIGH_RES_LOGOS", "false") == "true"

  # Set by `bin/rails security:backfill_encryption` once every model/field it
  # covers has been re-encrypted with zero failures. Read at boot (see
  # ActiveRecordEncryptionConfig.backfill_completed?) to decide whether the
  # legacy-plaintext fallback (support_unencrypted_data/extend_queries in
  # config/initializers/active_record_encryption.rb) is still needed.
  # Versioned rather than a plain boolean so that a *future* expansion of the
  # backfill task's model coverage doesn't get silently skipped for installs
  # that completed a backfill under an older, narrower version.
  field :encryption_backfill_completed_version, type: :integer, default: 0

  BRAND_FETCH_LOGO_SIZE_STANDARD = 40
  BRAND_FETCH_LOGO_SIZE_HIGH_RES = 120
  # Matches both legacy single-segment URLs (`/apple.com/icon/...`) and
  # explicit type-routed URLs introduced 2026 (`/crypto/BTC/icon/...`,
  # `/domain/apple.com/icon/...`). `[^?]+` reaches across the extra slash
  # so transform_brand_fetch_url can rewrite the size params on both shapes.
  BRAND_FETCH_URL_PATTERN = %r{(https://cdn\.brandfetch\.io/[^?]+/icon/fallback/lettermark/)w/\d+/h/\d+(\?c=.+)}

  def self.brand_fetch_logo_size
    brand_fetch_high_res_logos ? BRAND_FETCH_LOGO_SIZE_HIGH_RES : BRAND_FETCH_LOGO_SIZE_STANDARD
  end

  # Transforms a stored Brandfetch URL to use the current logo size and client
  # id. Stored URLs keep the client id they were generated with, so without
  # this a changed id in Self-Hosting settings would leave them broken.
  def self.transform_brand_fetch_url(url)
    return url unless url.present? && url.match?(BRAND_FETCH_URL_PATTERN)

    size = brand_fetch_logo_size
    url = url.gsub(BRAND_FETCH_URL_PATTERN, "\\1w/#{size}/h/#{size}\\2")

    client_id = brand_fetch_client_id
    return url if client_id.blank?

    url.sub(/\?c=[^&]*/) { "?c=#{client_id}" }
  end

  def self.brand_fetch_icon_url(identifier, fallback: "lettermark", namespace: nil, width: nil, height: nil)
    return nil if identifier.blank? || brand_fetch_client_id.blank?

    w = width || brand_fetch_logo_size
    h = height || brand_fetch_logo_size
    path = [ namespace, identifier ].compact_blank.join("/")

    "https://cdn.brandfetch.io/#{path}/icon/fallback/#{fallback}/w/#{w}/h/#{h}?c=#{brand_fetch_client_id}"
  end

  # Provider selection
  # A Proc default is read on every call, so a blank variable (VAR= in compose) means unset
  DEFAULT_EXCHANGE_RATE_PROVIDER = "twelve_data"

  # Registry names are lowercase, so " Frankfurter " in compose means frankfurter
  def self.exchange_rate_provider_from_env
    ENV["EXCHANGE_RATE_PROVIDER"].to_s.strip.downcase.presence
  end

  field :exchange_rate_provider, type: :string, default: -> { exchange_rate_provider_from_env || DEFAULT_EXCHANGE_RATE_PROVIDER }
  DEFAULT_SECURITIES_PROVIDER = "twelve_data"

  field :securities_provider, type: :string, default: -> { ENV["SECURITIES_PROVIDER"].presence || DEFAULT_SECURITIES_PROVIDER }

  # Multi-provider: comma-separated list of enabled securities providers
  field :securities_providers, type: :string, default: ENV.fetch("SECURITIES_PROVIDERS", "")

  # New provider API keys (encrypted at rest — see EncryptedSettingFields below)
  field :tiingo_api_key, type: :string, default: ENV["TIINGO_API_KEY"]
  field :eodhd_api_key, type: :string, default: ENV["EODHD_API_KEY"]
  field :alpha_vantage_api_key, type: :string, default: ENV["ALPHA_VANTAGE_API_KEY"]
  field :tinkoff_invest_api_key, type: :string, default: ENV["TINKOFF_INVEST_API_KEY"]
  # Mansa API (mansaapi.com) — African exchanges, including NGX (Nigeria),
  # which none of the providers above cover. See Provider::Mansa.
  field :mansa_api_key, type: :string, default: ENV["MANSA_API_KEY"]

  # Property valuation (AVM) provider API keys
  field :rentcast_api_key, type: :string, default: ENV["RENTCAST_API_KEY"]
  field :realie_api_key, type: :string, default: ENV["REALIE_API_KEY"]
  field :chimnie_api_key, type: :string, default: ENV["CHIMNIE_API_KEY"]
  field :terrascoutx_api_key, type: :string, default: ENV["TERRASCOUTX_API_KEY"]

  # Browser push (VAPID). WebPush::Client prefers the environment variables and
  # falls back to these, so self-hosters can configure push without a console.
  field :web_push_vapid_public_key, type: :string, default: ENV["WEB_PUSH_VAPID_PUBLIC_KEY"]
  field :web_push_vapid_private_key, type: :string, default: ENV["WEB_PUSH_VAPID_PRIVATE_KEY"]
  field :web_push_vapid_subject, type: :string, default: ENV["WEB_PUSH_VAPID_SUBJECT"]

  # Instance-wide Plaid credentials; provider configuration handles ENV fallback.
  field :plaid_secret, type: :string
  field :plaid_eu_secret, type: :string

  # Transparent encryption for API key fields.  The `field` macro defines the
  # raw getter/setter on the class.  By prepending this module we intercept
  # reads (decrypt) and writes (encrypt) while `super` delegates to the
  # original getter/setter generated by rails-settings-cached.
  #
  # Backward-compatible: if decryption fails (e.g. the value was stored before
  # encryption was enabled) the raw value is returned as-is.
  module EncryptedSettingFields
    ENCRYPTED_FIELDS = %i[
      twelve_data_api_key
      tiingo_api_key
      eodhd_api_key
      alpha_vantage_api_key
      tinkoff_invest_api_key
      mansa_api_key
      rentcast_api_key
      realie_api_key
      chimnie_api_key
      terrascoutx_api_key
      openai_access_token
      anthropic_access_token
      jev_api_key
      external_assistant_token
      plaid_secret
      plaid_eu_secret
      web_push_vapid_private_key
    ].freeze

    ENCRYPTED_FIELDS.each do |field_name|
      define_method(field_name) do
        raw = super()
        decrypt_setting(raw)
      end

      define_method(:"#{field_name}=") do |value|
        super(encrypt_setting(value))
      end
    end

    # The value saved for `field_name`, or nil when none is saved: never the field's default, which
    # for several fields is this process's ENV (the AI config data migration reads only what was
    # set in the UI).
    def stored(field_name)
      row = find_by(var: field_name.to_s)
      return unless row

      ENCRYPTED_FIELDS.include?(field_name.to_sym) ? decrypt_setting(row.value) : row.value
    end

    # What the accessor returns, read from the database now rather than through the settings
    # cache, which on an install without REDIS_URL is per process and can hold a replaced value.
    def saved_or_default(field_name)
      value = stored(field_name)
      return value unless value.nil?

      field = defined_fields.find { _1.key == field_name.to_s }
      field.deserialize(field.default_value)
    end

    # The settings key is derived from SECRET_KEY_BASE alone, so it is not
    # covered by Active Record encryption's `previous` schemes. After a
    # SECRET_KEY_BASE change, stored values only decrypt with the old value;
    # the getters above would then return the ciphertext itself. This moves
    # every value the old key decrypts to the current key. Values neither key
    # decrypts are left alone: they are either plaintext from before
    # encryption (still readable) or need to be re-entered.
    def reencrypt_secrets_from(old_secret_key_base, dry_run: true)
      raise ArgumentError, "old secret_key_base is blank" if old_secret_key_base.blank?

      old_encryptor = build_setting_encryptor(old_secret_key_base)
      stored = where(var: ENCRYPTED_FIELDS.map(&:to_s)).to_h { |row| [ row.var.to_sym, row.value ] }

      transaction do
        ENCRYPTED_FIELDS.index_with do |field_name|
          value = stored[field_name]
          next :not_stored if value.blank?
          next :current unless try_decrypt(setting_encryptor, value).nil?

          plaintext = try_decrypt(old_encryptor, value)
          next :not_decryptable if plaintext.nil?
          next :would_reencrypt if dry_run

          public_send(:"#{field_name}=", plaintext)
          :reencrypted
        end
      end
    end

    private

      def setting_encryptor
        @setting_encryptor ||= build_setting_encryptor(Rails.application.secret_key_base)
      end

      def build_setting_encryptor(secret_key_base)
        key = ActiveSupport::KeyGenerator.new(secret_key_base).generate_key("setting_encryption", 32)
        ActiveSupport::MessageEncryptor.new(key)
      end

      def try_decrypt(encryptor, value)
        encryptor.decrypt_and_verify(value)
      rescue ActiveSupport::MessageVerifier::InvalidSignature,
             ActiveSupport::MessageEncryptor::InvalidMessage
        nil
      end

      def encrypt_setting(value)
        return value if value.blank?
        setting_encryptor.encrypt_and_sign(value)
      end

      def decrypt_setting(value)
        return value if value.blank?

        # Value was stored before encryption was enabled — return as-is.
        # It will be re-encrypted on next write.
        try_decrypt(setting_encryptor, value) || value
      end
  end

  class << self
    prepend EncryptedSettingFields
  end

  def self.enabled_securities_providers
    plural = ENV["SECURITIES_PROVIDERS"].presence || securities_providers.presence
    if plural.present?
      plural.to_s.split(",").map(&:strip).reject(&:blank?)
    else
      # Backward compat: fall back to singular setting
      [ ENV["SECURITIES_PROVIDER"].presence || securities_provider.presence ].compact
    end
  end

  # Sync settings - check both provider env vars for default
  # Only defaults to true if neither provider explicitly disables pending
  SYNCS_INCLUDE_PENDING_DEFAULT = begin
    simplefin = ENV.fetch("SIMPLEFIN_INCLUDE_PENDING", "1") == "1"
    plaid = ENV.fetch("PLAID_INCLUDE_PENDING", "1") == "1"
    simplefin && plaid
  end
  field :syncs_include_pending, type: :boolean, default: SYNCS_INCLUDE_PENDING_DEFAULT
  # Controls when Plaid's billable `/transactions/refresh` endpoint is called:
  # - "never": never call `/transactions/refresh` (rely solely on `/transactions/sync`, $0/call)
  # - "manual" (default): only call `/transactions/refresh` on explicit user-triggered syncs
  # - "all": also call `/transactions/refresh` on automatic and scheduled syncs
  # PLAID_TRANSACTIONS_REFRESH_MODE overrides this setting when set to a valid mode.
  PLAID_TRANSACTIONS_REFRESH_MODES = %w[never manual all].freeze
  DEFAULT_PLAID_TRANSACTIONS_REFRESH_MODE = "manual"
  field :plaid_transactions_refresh_mode, type: :string, default: DEFAULT_PLAID_TRANSACTIONS_REFRESH_MODE

  def self.plaid_transactions_refresh_mode_env_value
    raw = ENV["PLAID_TRANSACTIONS_REFRESH_MODE"].to_s.strip.downcase
    return nil unless PLAID_TRANSACTIONS_REFRESH_MODES.include?(raw)

    raw
  end

  def self.plaid_transactions_refresh_mode_in_effect
    env_value = plaid_transactions_refresh_mode_env_value
    return env_value if env_value

    stored = plaid_transactions_refresh_mode.to_s.strip.downcase
    PLAID_TRANSACTIONS_REFRESH_MODES.include?(stored) ? stored : DEFAULT_PLAID_TRANSACTIONS_REFRESH_MODE
  end

  def self.plaid_manual_refresh_transactions_enabled?
    plaid_transactions_refresh_mode_in_effect != "never"
  end

  def self.plaid_auto_refresh_transactions_enabled?
    plaid_transactions_refresh_mode_in_effect == "all"
  end

  def self.plaid_transactions_refresh_enabled?(automatic: false)
    automatic ? plaid_auto_refresh_transactions_enabled? : plaid_manual_refresh_transactions_enabled?
  end

  field :auto_sync_enabled, type: :boolean, default: ENV.fetch("AUTO_SYNC_ENABLED", "1") == "1"
  field :auto_sync_time, type: :string, default: ENV.fetch("AUTO_SYNC_TIME", "02:22")
  field :auto_sync_timezone, type: :string, default: ENV.fetch("AUTO_SYNC_TIMEZONE", "UTC")

  # Daily market data (security price) import — mirrors auto_sync_* above.
  # Default time intentionally unchanged from the previous hardcoded
  # config/schedule.yml entry (22:00 UTC, ~1h after NYSE close) so existing
  # installations see no behavior change unless they actively reconfigure it.
  field :market_data_sync_enabled, type: :boolean, default: ENV.fetch("MARKET_DATA_SYNC_ENABLED", "1") == "1"

  # The page cache (see PageCache). Each value comes from its environment
  # variable when that is set and in range, else from the Self-Hosting form,
  # else the default; an out-of-range value from either is ignored.
  #
  # How long a cached page is kept when nobody opens it.
  PAGE_CACHE_DAYS_DEFAULT = 7
  PAGE_CACHE_DAYS_RANGE = 1..365
  field :page_cache_days, type: :integer
  # The most all cached pages may take together, in megabytes.
  PAGE_CACHE_MAX_MB_DEFAULT = 100
  PAGE_CACHE_MAX_MB_RANGE = 1..100_000
  field :page_cache_max_mb, type: :integer
  # After its data changes, a cached page is still served while it is rebuilt
  # in the background, but rebuilt at most once in this many minutes. 0
  # rebuilds on the first visit after every change.
  PAGE_CACHE_COOLDOWN_MINUTES_DEFAULT = 60
  PAGE_CACHE_COOLDOWN_MINUTES_RANGE = 0..10_080
  field :page_cache_cooldown_minutes, type: :integer

  PAGE_CACHE_SETTINGS = {
    page_cache_days: [ PAGE_CACHE_DAYS_RANGE, PAGE_CACHE_DAYS_DEFAULT ],
    page_cache_max_mb: [ PAGE_CACHE_MAX_MB_RANGE, PAGE_CACHE_MAX_MB_DEFAULT ],
    page_cache_cooldown_minutes: [ PAGE_CACHE_COOLDOWN_MINUTES_RANGE, PAGE_CACHE_COOLDOWN_MINUTES_DEFAULT ]
  }.freeze

  def self.page_cache_value(name)
    range, default = PAGE_CACHE_SETTINGS.fetch(name)
    page_cache_env_value(name) || [ public_send(name) ].find { |value| value && range.cover?(value) } || default
  end

  # The environment's value when it is a usable override (a whole number in
  # range), else nil: an invalid one is ignored, so it neither applies nor
  # locks the setting.
  def self.page_cache_env_value(name)
    range, _default = PAGE_CACHE_SETTINGS.fetch(name)
    from_env = Integer(ENV[name.to_s.upcase].to_s.strip, 10, exception: false)
    from_env if from_env && range.cover?(from_env)
  end

  def self.page_cache_ttl
    page_cache_value(:page_cache_days).days
  end

  def self.page_cache_max_mb_in_effect
    page_cache_value(:page_cache_max_mb)
  end

  def self.page_cache_cooldown
    page_cache_value(:page_cache_cooldown_minutes).minutes
  end
  field :market_data_sync_time, type: :string, default: ENV.fetch("MARKET_DATA_SYNC_TIME", "22:00")
  field :market_data_sync_timezone, type: :string, default: ENV.fetch("MARKET_DATA_SYNC_TIMEZONE", "UTC")

  AUTO_SYNC_TIME_FORMAT = /\A([01]?\d|2[0-3]):([0-5]\d)\z/

  def self.valid_auto_sync_time?(time_str)
    return false if time_str.blank?
    AUTO_SYNC_TIME_FORMAT.match?(time_str.to_s.strip)
  end

  def self.valid_auto_sync_timezone?(timezone_str)
    return false if timezone_str.blank?
    ActiveSupport::TimeZone[timezone_str].present?
  end

  # Dynamic fields are now stored as individual entries with "dynamic:" prefix
  # This prevents race conditions and ensures each field is independently managed

  # Onboarding and app settings
  ONBOARDING_STATES = %w[open closed invite_only].freeze
  DEFAULT_ONBOARDING_STATE = begin
    env_value = ENV["ONBOARDING_STATE"].to_s.presence || "open"
    ONBOARDING_STATES.include?(env_value) ? env_value : "open"
  end

  field :onboarding_state, type: :string, default: DEFAULT_ONBOARDING_STATE
  field :require_invite_for_signup, type: :boolean, default: false
  field :require_email_confirmation, type: :boolean, default: ENV.fetch("REQUIRE_EMAIL_CONFIRMATION", "true") == "true"
  field :invite_only_default_family_id, type: :string, default: nil
  # Opt-in for self-hosted demo refresh. Managed hosting retains its scheduled behavior.
  field :demo_family_refresh_enabled, type: :boolean, default: false
  field :demo_family_refresh_family_id, type: :string, default: nil

  def self.validate_onboarding_state!(state)
    return if ONBOARDING_STATES.include?(state)

    raise ValidationError, I18n.t("settings.hostings.update.invalid_onboarding_state")
  end

  class << self
    alias_method :raw_onboarding_state, :onboarding_state
    alias_method :raw_onboarding_state=, :onboarding_state=
    alias_method :raw_openai_model, :openai_model
    alias_method :raw_openai_model=, :openai_model=
    alias_method :raw_llm_provider, :llm_provider

    # The env var wins over a stored choice, like the other AI settings.
    def llm_provider
      ENV["LLM_PROVIDER"].presence || raw_llm_provider
    end

    def onboarding_state
      value = raw_onboarding_state
      return "invite_only" if value.blank? && require_invite_for_signup

      value.presence || DEFAULT_ONBOARDING_STATE
    end

    def onboarding_state=(state)
      validate_onboarding_state!(state)
      self.require_invite_for_signup = state == "invite_only"
      self.raw_onboarding_state = state
    end

    def openai_model=(value)
      old_value = raw_openai_model
      self.raw_openai_model = value

      if old_value != value && old_value.present?
        Rails.logger.info("OpenAI model changed from #{old_value} to #{value}, clearing AI cache for all families")
        Family.find_each do |family|
          ClearAiCacheJob.perform_later(family)
        end
      end
    end

    # Support dynamic field access via bracket notation
    # First checks if it's a declared field, then falls back to individual dynamic entries
    def [](key)
      key_str = key.to_s

      # Check if it's a declared field first
      if respond_to?(key_str)
        public_send(key_str)
      else
        # Fall back to dynamic entries, read from rails-settings-cached's
        # shared settings cache (one query per cache cycle) instead of one
        # query per key (N+1).
        _all_settings[dynamic_key_name(key_str)]
      end
    end

    def []=(key, value)
      key_str = key.to_s

      # If it's a declared field, use the setter
      if respond_to?("#{key_str}=")
        public_send("#{key_str}=", value)
      else
        # Store as individual dynamic entry
        dynamic_key = dynamic_key_name(key_str)
        if value.nil?
          where(var: dynamic_key).destroy_all
          clear_cache
        else
          # Use upsert for atomic insert/update to avoid race conditions
          upsert({ var: dynamic_key, value: value.to_yaml }, unique_by: :var)
          clear_cache
        end
      end
    end

    # Check if a dynamic field exists (useful to distinguish nil value vs missing key)
    def key?(key)
      key_str = key.to_s
      return true if respond_to?(key_str)

      # Check if dynamic entry exists
      where(var: dynamic_key_name(key_str)).exists?
    end

    # Delete a dynamic field
    def delete(key)
      key_str = key.to_s
      return nil if respond_to?(key_str) # Can't delete declared fields

      dynamic_key = dynamic_key_name(key_str)
      value = self[key_str]
      where(var: dynamic_key).destroy_all
      clear_cache
      value
    end

    # List all dynamic field keys (excludes declared fields)
    def dynamic_keys
      where("var LIKE ?", "dynamic:%").pluck(:var).map { |var| var.sub(/^dynamic:/, "") }
    end

    private

      def dynamic_key_name(key_str)
        "dynamic:#{key_str}"
      end
  end

  # Validates OpenAI configuration requires model when custom URI base is set
  def self.validate_openai_config!(uri_base: nil, model: nil)
    # Use provided values or current settings
    uri_base_value = uri_base.nil? ? openai_uri_base : uri_base
    model_value = model.nil? ? openai_model : model

    # If a custom URI base is set, model must also be set. OpenAI's own
    # hosts (including regional ones) fall back to the default model.
    if Provider::Openai.custom_endpoint?(uri_base_value) && model_value.blank?
      raise ValidationError, "OpenAI model is required when custom URI base is configured"
    end
  end
end
