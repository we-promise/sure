class Settings::HostingsController < ApplicationController
  layout "settings"

  # Minimum accepted value for each configurable numeric LLM field. Mirrors the
  # `min:` attribute on the form inputs in `_openai_settings.html.erb` and
  # `_llm_provider_selector.html.erb`, so the controller rejects what the
  # browser-side validator would reject.
  LLM_NUMERIC_MINIMUMS = {
    llm_context_window: 256,
    llm_max_response_tokens: 64,
    llm_max_items_per_call: 1,
    openai_request_timeout: Provider::Openai::MIN_REQUEST_TIMEOUT,
    ai_response_timeout: Ai::Config::MIN_TURN_SECONDS,
    ai_health_probe_timeout: 1
  }.freeze

  guard_feature unless: -> { self_hosted? }

  before_action :ensure_admin, only: [ :update, :clear_cache, :disconnect_external_assistant, :generate_web_push_keys ]
  before_action :ensure_instance_settings_manager, only: [ :update, :disconnect_external_assistant, :generate_web_push_keys ]
  before_action :ensure_super_admin_for_onboarding, only: :update
  before_action :ensure_super_admin, only: :reset_market_data
  around_action :reload_ai_config, only: [ :update, :disconnect_external_assistant ]

  def show
    @breadcrumbs = [
      [ t("breadcrumbs.home"), root_path ],
      [ t("breadcrumbs.self_hosting"), nil ]
    ]
    @ai_config_source = Ai::Config.current.source

    # Determine which providers are currently selected
    exchange_rate_provider = ExchangeRate.configured_provider_name
    enabled_securities = Setting.enabled_securities_providers

    # Show provider settings if used for FX or enabled for securities
    @show_twelve_data_settings = exchange_rate_provider == "twelve_data" || enabled_securities.include?("twelve_data")
    @show_yahoo_finance_settings = exchange_rate_provider == "yahoo_finance" || enabled_securities.include?("yahoo_finance")
    @show_tiingo_settings = enabled_securities.include?("tiingo")
    @show_eodhd_settings = enabled_securities.include?("eodhd")
    @show_alpha_vantage_settings = enabled_securities.include?("alpha_vantage")
    @show_mansa_settings = enabled_securities.include?("mansa")
    tinkoff_invest_checked = enabled_securities.include?("tinkoff_invest")
    tinkoff_invest_configured = ENV["TINKOFF_INVEST_API_KEY"].present? || Setting.tinkoff_invest_api_key.present?
    @show_tinkoff_invest_settings = tinkoff_invest_checked || enabled_securities.include?("moex_public") || tinkoff_invest_configured
    @tinkoff_invest_moex_only = @show_tinkoff_invest_settings && !tinkoff_invest_checked

    # Only fetch provider data if we're showing the section
    if @show_twelve_data_settings
      twelve_data_provider = Provider::Registry.get_provider(:twelve_data)
      @twelve_data_usage = twelve_data_provider&.usage
      @plan_restricted_securities = Current.family.securities_with_plan_restrictions(provider: "TwelveData")
    end

    if @show_yahoo_finance_settings
      @yahoo_finance_provider = Provider::Registry.get_provider(:yahoo_finance)
      @yahoo_finance_health_status = @yahoo_finance_provider&.health_status || :unknown
    end

    # Property valuation (AVM) providers — usage is shown against their tight
    # monthly request caps when a key is configured
    @rentcast_usage = Provider::Registry.get_provider(:rentcast)&.usage
    @realie_usage = Provider::Registry.get_provider(:realie)&.usage
    @chimnie_usage = Provider::Registry.get_provider(:chimnie)&.usage
    @market_data_refreshable = market_data_provider_configured?
    @terrascoutx_usage = Provider::Registry.get_provider(:terrascoutx)&.usage

    load_external_assistant_models
  end

  def update
    if hosting_params.key?(:onboarding_state)
      onboarding_state = hosting_params[:onboarding_state].to_s
      Setting.onboarding_state = onboarding_state
    end

    if hosting_params.key?(:demo_family_refresh_enabled) || hosting_params.key?(:demo_family_refresh_family_id)
      unless Current.user.super_admin?
        return redirect_to settings_hosting_path, alert: t(".not_authorized")
      end
      if hosting_params.key?(:demo_family_refresh_family_id)
        family_id = hosting_params[:demo_family_refresh_family_id].presence
        demo_email = Rails.application.config_for(:demo).with_indifferent_access.fetch(:email)
        unless family_id.nil? || User.admin.exists?(family_id: family_id, email: demo_email) && !User.super_admin.exists?(family_id: family_id)
          raise Setting::ValidationError, t(".invalid_demo_family")
        end
        if family_id.nil? && Setting.demo_family_refresh_enabled && hosting_params[:demo_family_refresh_enabled] != "0"
          raise Setting::ValidationError, t(".select_demo_family")
        end
        Setting.demo_family_refresh_family_id = family_id
      end
      if hosting_params.key?(:demo_family_refresh_enabled)
        if hosting_params[:demo_family_refresh_enabled] == "1" && Setting.demo_family_refresh_family_id.blank?
          raise Setting::ValidationError, t(".select_demo_family")
        end
        Setting.demo_family_refresh_enabled = hosting_params[:demo_family_refresh_enabled] == "1"
      end
    end

    if hosting_params.key?(:require_email_confirmation)
      Setting.require_email_confirmation = hosting_params[:require_email_confirmation]
    end

    if hosting_params.key?(:invite_only_default_family_id)
      value = hosting_params[:invite_only_default_family_id].presence
      Setting.invite_only_default_family_id = value
    end

    if hosting_params.key?(:brand_fetch_client_id)
      Setting.brand_fetch_client_id = hosting_params[:brand_fetch_client_id]
    end

    if hosting_params.key?(:brand_fetch_high_res_logos)
      Setting.brand_fetch_high_res_logos = hosting_params[:brand_fetch_high_res_logos] == "1"
    end

    update_web_push_settings

    if hosting_params.key?(:ai_local_chat_first)
      Setting.ai_local_chat_first = hosting_params[:ai_local_chat_first] == "1"
    end

    if hosting_params.key?(:chat_retention_days)
      raw = hosting_params[:chat_retention_days].to_s.strip
      days = raw.empty? ? 0 : (Integer(raw, 10) rescue nil)
      range = Setting::CHAT_RETENTION_DAYS_RANGE
      raise Setting::ValidationError, t(".invalid_chat_retention_days", maximum: range.max) unless days && range.cover?(days)

      Setting.chat_retention_days = days
    end

    update_encrypted_setting(:twelve_data_api_key)

    if hosting_params.key?(:exchange_rate_provider)
      Setting.exchange_rate_provider = hosting_params[:exchange_rate_provider]
    end

    if hosting_params.key?(:securities_provider)
      Setting.securities_provider = hosting_params[:securities_provider]
    end

    if hosting_params.key?(:securities_providers)
      new_providers = Array(hosting_params[:securities_providers]).reject(&:blank?) & Security.valid_price_providers
      old_providers = Setting.enabled_securities_providers

      Setting.securities_providers = new_providers.join(",")

      Setting.securities_provider = "" if new_providers.empty?

      # Mark securities linked to removed providers as offline so they aren't
      # silently queried against an incompatible fallback provider (e.g. MFAPI
      # scheme codes sent to TwelveData). The price_provider is preserved so
      # provider_status can report :provider_unavailable.
      removed = old_providers - new_providers
      removed.each do |removed_provider|
        Security.where(price_provider: removed_provider, offline: false)
                .in_batches.update_all(offline: true, offline_reason: "provider_disabled")
      end

      # Bring securities back online when their provider is re-enabled — but only
      # those that were taken offline by a provider toggle, not by health checks.
      added = new_providers - old_providers
      added.each do |added_provider|
        Security.where(price_provider: added_provider, offline: true, offline_reason: "provider_disabled")
                .in_batches.update_all(offline: false, offline_reason: nil, failed_fetch_count: 0, failed_fetch_at: nil)
      end
    end

    update_encrypted_setting(:tiingo_api_key)
    update_encrypted_setting(:eodhd_api_key)
    update_encrypted_setting(:alpha_vantage_api_key)
    update_encrypted_setting(:tinkoff_invest_api_key)
    update_encrypted_setting(:mansa_api_key)
    update_encrypted_setting(:rentcast_api_key)
    update_encrypted_setting(:realie_api_key)
    update_encrypted_setting(:chimnie_api_key)
    update_encrypted_setting(:terrascoutx_api_key)

    if hosting_params.key?(:syncs_include_pending)
      Setting.syncs_include_pending = hosting_params[:syncs_include_pending] == "1"
    end

    if hosting_params.key?(:plaid_transactions_refresh_mode)
      mode = hosting_params[:plaid_transactions_refresh_mode].to_s.strip.downcase
      unless Setting::PLAID_TRANSACTIONS_REFRESH_MODES.include?(mode)
        flash[:alert] = t(".invalid_plaid_refresh_mode")
        return redirect_to settings_hosting_path
      end

      Setting.plaid_transactions_refresh_mode = mode
    end

    sync_settings_changed = false

    if hosting_params.key?(:auto_sync_enabled)
      Setting.auto_sync_enabled = hosting_params[:auto_sync_enabled] == "1"
      sync_settings_changed = true
    end

    if hosting_params.key?(:auto_sync_time)
      time_value = hosting_params[:auto_sync_time]
      unless Setting.valid_auto_sync_time?(time_value)
        flash[:alert] = t(".invalid_sync_time")
        return redirect_to settings_hosting_path
      end

      Setting.auto_sync_time = time_value
      Setting.auto_sync_timezone = current_user_timezone
      sync_settings_changed = true
    end

    if sync_settings_changed
      sync_auto_sync_scheduler!
    end

    market_data_sync_settings_changed = false

    if hosting_params.key?(:market_data_sync_enabled)
      Setting.market_data_sync_enabled = hosting_params[:market_data_sync_enabled] == "1"
      market_data_sync_settings_changed = true
    end

    if hosting_params.key?(:market_data_sync_time)
      time_value = hosting_params[:market_data_sync_time]
      unless Setting.valid_auto_sync_time?(time_value)
        flash[:alert] = t(".invalid_sync_time")
        return redirect_to settings_hosting_path
      end

      Setting.market_data_sync_time = time_value
      Setting.market_data_sync_timezone = current_user_timezone
      market_data_sync_settings_changed = true
    end

    if market_data_sync_settings_changed
      sync_market_data_scheduler!
    end

    update_encrypted_setting(:openai_access_token)

    # Validate OpenAI configuration before updating
    if hosting_params.key?(:openai_uri_base) || hosting_params.key?(:openai_model)
      Setting.validate_openai_config!(
        uri_base: hosting_params[:openai_uri_base],
        model: hosting_params[:openai_model]
      )
    end

    if hosting_params.key?(:openai_uri_base)
      Setting.openai_uri_base = hosting_params[:openai_uri_base]
    end

    if hosting_params.key?(:openai_model)
      Setting.openai_model = hosting_params[:openai_model]
    end

    if hosting_params.key?(:openai_json_mode)
      Setting.openai_json_mode = hosting_params[:openai_json_mode].presence
    end

    update_encrypted_setting(:anthropic_access_token)

    if hosting_params.key?(:anthropic_base_url)
      raw_base_url = hosting_params[:anthropic_base_url].to_s.strip
      if raw_base_url.blank?
        Setting.anthropic_base_url = nil
      else
        parsed = URI.parse(raw_base_url) rescue nil
        unless parsed.is_a?(URI::HTTP)
          raise Setting::ValidationError, t(".invalid_anthropic_base_url")
        end
        # A custom Anthropic-compatible endpoint requires a model — Provider::Anthropic
        # raises without one. Validate the pair together (mirrors the OpenAI branch), using
        # the submitted model when present so a blanked model field is caught too.
        effective_model =
          if hosting_params.key?(:anthropic_model)
            hosting_params[:anthropic_model].to_s.strip
          else
            Setting.anthropic_model.to_s.strip
          end
        if effective_model.blank?
          raise Setting::ValidationError, t(".anthropic_model_required_for_base_url")
        end
        Setting.anthropic_base_url = raw_base_url
      end
    end

    if hosting_params.key?(:anthropic_model)
      Setting.anthropic_model = hosting_params[:anthropic_model].presence
    end

    if hosting_params.key?(:llm_provider)
      provider = hosting_params[:llm_provider].to_s
      if %w[openai anthropic].include?(provider)
        Setting.llm_provider = provider
      end
    end

    update_encrypted_setting(:jev_api_key)

    if hosting_params.key?(:jev_endpoint)
      raw_endpoint = hosting_params[:jev_endpoint].to_s.strip
      stored_endpoint = Setting.jev_endpoint
      if stored_endpoint.present? && raw_endpoint == Ai::Instrumentation::Redactor.url(stored_endpoint)
        # The field shows the stored endpoint redacted, and auto-submits on
        # blur, so this is the page echoing it back, not a change. Saving it
        # would strip the credentials the operator put in the URL.
      elsif raw_endpoint.blank?
        Setting.jev_endpoint = nil
      else
        # Ai::LegacyEnvConfig::Jev owns the rules, so the form, JEV_ENDPOINT and the
        # config can't drift apart; the controller only turns a rejection into a
        # message instead of a 500.
        unless Ai::LegacyEnvConfig::Jev.endpoint_allowed?(raw_endpoint)
          raise Setting::ValidationError, t(".invalid_jev_endpoint")
        end
        if Ai::LegacyEnvConfig::Jev.unsupported_reason(raw_endpoint)
          raise Setting::ValidationError, t(".unsupported_jev_endpoint")
        end
        Setting.jev_endpoint = raw_endpoint
      end
    end

    if hosting_params.key?(:jev_model)
      Setting.jev_model = hosting_params[:jev_model].presence
    end

    Setting::PAGE_CACHE_SETTINGS.each do |key, (range, _default)|
      next unless hosting_params.key?(key) && Setting.page_cache_env_value(key).nil?

      raw = hosting_params[key].to_s.strip
      value = raw.presence && (Integer(raw, 10) rescue nil)
      if raw.present? && !range.cover?(value)
        raise Setting::ValidationError, t(".invalid_#{key}", minimum: range.min, maximum: range.max)
      end
      Setting.public_send("#{key}=", value)
    end

    LLM_NUMERIC_MINIMUMS.each do |key, minimum|
      next unless hosting_params.key?(key)
      raw = hosting_params[key].to_s.strip
      if raw.blank?
        Setting.public_send("#{key}=", nil)
        next
      end
      parsed = Integer(raw, 10) rescue nil
      if parsed.nil? || parsed < minimum
        scope = key == :llm_max_items_per_call ? "llm_provider_selector" : "openai_settings"
        label = t("settings.hostings.#{scope}.#{key.to_s.delete_prefix("llm_")}_label")
        raise Setting::ValidationError, t(".invalid_llm_budget", field: label, minimum: minimum)
      end
      Setting.public_send("#{key}=", parsed)
    end

    reselect_external_agent = update_external_assistant_settings!

    update_assistant_type
    update_categorization_provider
    update_categorization_tuning

    if reselect_external_agent
      redirect_to settings_hosting_path, alert: t("settings.hostings.assistant_settings.external_agent_reselect")
    else
      redirect_to settings_hosting_path, notice: t(".success")
    end
  rescue Setting::ValidationError => error
    # Preserve user-submitted OpenAI config so the form re-renders with their
    # input intact (issue #1824). The form auto-submits on blur, so a partial
    # entry (e.g. URI base before model) hits validation and would otherwise
    # be wiped because the view reads from the unchanged Setting.* values.
    @openai_uri_base_input = hosting_params[:openai_uri_base] if hosting_params.key?(:openai_uri_base)
    @openai_model_input = hosting_params[:openai_model] if hosting_params.key?(:openai_model)
    @anthropic_base_url_input = hosting_params[:anthropic_base_url] if hosting_params.key?(:anthropic_base_url)
    @anthropic_model_input = hosting_params[:anthropic_model] if hosting_params.key?(:anthropic_model)
    @jev_endpoint_input = hosting_params[:jev_endpoint] if hosting_params.key?(:jev_endpoint)
    @jev_model_input = hosting_params[:jev_model] if hosting_params.key?(:jev_model)
    if hosting_params.key?(:web_push_vapid_public_key)
      @web_push_vapid_public_key_input = hosting_params[:web_push_vapid_public_key]
    end
    if hosting_params.key?(:web_push_vapid_subject)
      @web_push_vapid_subject_input = hosting_params[:web_push_vapid_subject]
    end
    flash.now[:alert] = error.message
    # Nothing was saved, so reload the agent options from the stored config;
    # otherwise the 422 page shows an empty, disabled agent dropdown.
    load_external_assistant_models
    render :show, status: :unprocessable_entity
  end

  def clear_cache
    DataCacheClearJob.perform_later(Current.family)
    redirect_to settings_hosting_path, notice: t(".cache_cleared")
  end

  def reset_market_data
    case MarketDataResetJob.enqueue_once
    when :queued then redirect_to settings_hosting_path, notice: t(".market_data_reset")
    when :already_queued then redirect_to settings_hosting_path, notice: t(".market_data_reset_already_queued")
    else redirect_to settings_hosting_path, alert: t(".market_data_reset_failed")
    end
  end

  # Creates a fresh VAPID keypair so self-hosters need no console. Replacing an
  # existing pair invalidates browser subscriptions made with it; each browser
  # re-subscribes the next time "Enable this device" is used.
  def generate_web_push_keys
    if ENV["WEB_PUSH_VAPID_PUBLIC_KEY"].present? || ENV["WEB_PUSH_VAPID_PRIVATE_KEY"].present?
      return redirect_to settings_hosting_path, alert: t(".env_configured")
    end

    key = WebPush.generate_key
    Setting.transaction do
      lock_web_push_settings!
      Setting.web_push_vapid_public_key = key.public_key
      Setting.web_push_vapid_private_key = key.private_key
      if ENV["WEB_PUSH_VAPID_SUBJECT"].blank? && uncached_web_push_setting(:web_push_vapid_subject).blank?
        Setting.web_push_vapid_subject = default_web_push_subject
      end
    end

    redirect_to settings_hosting_path, notice: t(".success")
  end

  def disconnect_external_assistant
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
    Setting.external_assistant_model = nil
    Setting.external_assistant_agent_id = nil
    Current.family.update!(assistant_type: "builtin")
    redirect_to settings_hosting_path, notice: t(".external_assistant_disconnected")
  rescue => e
    Rails.logger.error("[External Assistant] Disconnect failed: #{e.message}")
    redirect_to settings_hosting_path, alert: t("settings.hostings.update.failure")
  end

  private
    # Strong parameters for the self-hosting settings form.
    # The AI settings on this page are the deprecated ones: an AI worker loads them into the ai_*
    # tables (Ai::ConfigReloadJob). Under the AI config file the file owns them, so they can't be
    # saved here.
    def reload_ai_config
      ai = action_name == "disconnect_external_assistant" ||
           hosting_params.keys.map(&:to_sym).intersect?(Ai::LegacyEnvConfig::SETTING_FIELDS)
      # The form sends its AI fields with any other save on it (the probe timeout), so only a
      # changed value is refused.
      if ai && Ai::Config.current.source == :config_file && (action_name != "update" || ai_settings_changed?)
        return redirect_to settings_hosting_path, alert: t("settings.hostings.ai_config_file_owned")
      end

      ai ? Ai::ConfigLoader.with_lock { yield } : yield
      Ai::ConfigReloadJob.perform_later if ai && Ai::Config.current.source != :config_file
    end

    # "********" stands for a saved key, as in update_encrypted_setting; a checkbox sends "0" or "1".
    def ai_settings_changed?
      hosting_params.to_h.any? do |name, value|
        next false unless Ai::LegacyEnvConfig::SETTING_FIELDS.include?(name.to_sym) && value != "********"

        saved = Setting.saved_or_default(name)   # not the cached value another process's load may have outdated
        submitted = saved.in?([ true, false ]) ? ActiveModel::Type::Boolean.new.cast(value) : value.to_s.strip
        submitted.to_s != saved.to_s
      end
    end

    def hosting_params
      return ActionController::Parameters.new unless params.key?(:setting)
      params.require(:setting).permit(:onboarding_state, :require_email_confirmation, :invite_only_default_family_id, :demo_family_refresh_enabled, :demo_family_refresh_family_id, :brand_fetch_client_id, :brand_fetch_high_res_logos, :web_push_vapid_public_key, :web_push_vapid_public_key_rendered, :web_push_vapid_private_key, :web_push_vapid_private_key_rendered, :web_push_vapid_subject, :web_push_vapid_subject_rendered, :twelve_data_api_key, :tiingo_api_key, :eodhd_api_key, :alpha_vantage_api_key, :tinkoff_invest_api_key, :mansa_api_key, :rentcast_api_key, :realie_api_key, :chimnie_api_key, :terrascoutx_api_key, :openai_access_token, :openai_uri_base, :openai_model, :openai_json_mode, :anthropic_access_token, :anthropic_base_url, :anthropic_model, :jev_api_key, :jev_endpoint, :jev_model, :categorization_provider, :llm_provider, :llm_context_window, :llm_max_response_tokens, :llm_max_items_per_call, :openai_request_timeout, :ai_response_timeout, :ai_health_probe_timeout, :ai_local_chat_first, :chat_retention_days, :exchange_rate_provider, :securities_provider, :syncs_include_pending, :plaid_transactions_refresh_mode, :auto_sync_enabled, :auto_sync_time, :market_data_sync_enabled, :market_data_sync_time, :page_cache_days, :page_cache_max_mb, :page_cache_cooldown_minutes, :external_assistant_url, :external_assistant_token, :external_assistant_model, securities_providers: [])
    end

    def load_external_assistant_models
      @external_assistant_models = []
      @external_assistant_catalog_error = nil
      return unless Current.family.effective_assistant_type == "external"

      config = Assistant::External.config
      return unless config.url.present? && config.token.present?

      # Rendered synchronously, so keep a stalled gateway from holding the page.
      @external_assistant_models = Assistant::External::ModelCatalog.new(
        url: config.url,
        token: config.token,
        open_timeout: 3,
        read_timeout: 5
      ).models
    rescue Assistant::External::ModelCatalog::Error => error
      @external_assistant_catalog_error = error.message
    end

    # Validates the submitted endpoint, token and agent together before any of
    # them is written, so a rejected change leaves the stored config untouched.
    # Returns true when the connection changed and the old agent must be reselected.
    def update_external_assistant_settings!
      keys = %i[external_assistant_url external_assistant_token external_assistant_model]
      return false unless keys.any? { |key| hosting_params.key?(key) }

      current = Assistant::External.config
      url = ENV["EXTERNAL_ASSISTANT_URL"].presence || submitted_external_assistant_url(current.url)
      token = ENV["EXTERNAL_ASSISTANT_TOKEN"].presence || submitted_external_assistant_token(current.token)
      connection_changed = url != current.url || token != current.token

      model_submitted = hosting_params.key?(:external_assistant_model)
      model = model_submitted ? hosting_params[:external_assistant_model].presence : Setting.external_assistant_model.presence
      raise Setting::ValidationError, t("settings.hostings.assistant_settings.external_agent_required") if model_submitted && model.blank?

      reselect = false
      if model_submitted
        unless external_assistant_model_ids(url, token).include?(model)
          raise Setting::ValidationError, t("settings.hostings.assistant_settings.external_agent_invalid") unless connection_changed

          # The agent list on the page came from the previous connection. Save
          # the new connection, but never pair it with an agent it does not offer.
          model = nil
          reselect = true
        end
      elsif connection_changed && model.present? && !Ai::LegacyEnvConfig.set?("EXTERNAL_ASSISTANT_MODEL")
        available = begin
          external_assistant_model_ids(url, token)
        rescue Setting::ValidationError
          []
        end
        unless available.include?(model)
          model = nil
          reselect = true
        end
      end

      Setting.transaction do
        Setting.external_assistant_url = hosting_params[:external_assistant_url] if hosting_params.key?(:external_assistant_url)
        update_encrypted_setting(:external_assistant_token)
        if model_submitted || reselect
          Setting.external_assistant_model = model
          Setting.external_assistant_agent_id = nil
        end
      end

      reselect
    end

    def submitted_external_assistant_url(current_url)
      return current_url unless hosting_params.key?(:external_assistant_url)

      hosting_params[:external_assistant_url].presence
    end

    def submitted_external_assistant_token(current_token)
      return current_token unless hosting_params.key?(:external_assistant_token)

      value = hosting_params[:external_assistant_token].to_s.strip
      value == "********" ? current_token : value.presence
    end

    def external_assistant_model_ids(url, token)
      Assistant::External::ModelCatalog.new(url: url, token: token).models.pluck(:id)
    rescue Assistant::External::ModelCatalog::Error => error
      raise Setting::ValidationError, t("settings.hostings.assistant_settings.agent_discovery_error", error: error.message)
    end

    # The instance's choice, for every family: `update` already requires whoever
    # manages instance settings. Guarded by the preview gate because the selector
    # that submits it is only rendered for opted-in users.
    def update_categorization_provider
      return unless hosting_params.key?(:categorization_provider)
      return if Ai::LegacyEnvConfig.set?("CATEGORIZATION_PROVIDER")
      return unless preview_features_enabled?

      provider = hosting_params[:categorization_provider].to_s
      return unless Ai::LegacyEnvConfig::CATEGORIZATION_PROVIDERS.include?(provider)

      Setting.categorization_provider = provider
    end

    # Family-scoped: how much this family trusts a calibrated answer, and how
    # often it lets a second model see its data. Validated here rather than
    # leaning on the DB check constraint, which would surface as a 500 instead
    # of the inline error the rest of this form gives.
    def update_categorization_tuning
      return unless params[:family].present?
      return unless preview_features_enabled?

      updates = {}

      if params[:family][:categorization_confidence_threshold].present?
        updates[:categorization_confidence_threshold] = unit_interval!(
          params[:family][:categorization_confidence_threshold],
          t("settings.hostings.categorization_provider_selector.confidence_threshold_label")
        )
      end

      if params[:family][:categorization_shadow_rate].present?
        updates[:categorization_shadow_rate] = unit_interval!(
          params[:family][:categorization_shadow_rate],
          t("settings.hostings.categorization_provider_selector.shadow_rate_label")
        )
      end

      Current.family.update!(updates) if updates.any?
    end

    def unit_interval!(raw, field_label)
      value = Float(raw.to_s.strip) rescue nil

      if value.nil? || value.negative? || value > 1
        raise Setting::ValidationError,
              t("settings.hostings.update.invalid_categorization_rate", field: field_label)
      end

      value
    end

    def update_assistant_type
      return unless params[:family].present? && params[:family][:assistant_type].present?

      assistant_type = params[:family][:assistant_type]
      Current.family.update!(assistant_type: assistant_type) if Family::ASSISTANT_TYPES.include?(assistant_type)
    end

    def ensure_admin
      redirect_to settings_hosting_path, alert: t(".not_authorized") unless Current.user.admin?
    end

    # Everything under params[:setting] is stored in the global Setting and
    # applies to every family; params[:family] only touches Current.family.
    def ensure_instance_settings_manager
      return unless action_name.in?(%w[disconnect_external_assistant generate_web_push_keys]) || params.key?(:setting)
      redirect_to settings_hosting_path, alert: t(".not_authorized") unless Current.user.manages_instance_settings?
    end

    def ensure_super_admin
      redirect_to settings_hosting_path, alert: t("settings.hostings.not_authorized") unless Current.user.super_admin?
    end

    def ensure_super_admin_for_onboarding
      onboarding_params = %i[onboarding_state invite_only_default_family_id]
      return unless onboarding_params.any? { |p| hosting_params.key?(p) }
      redirect_to settings_hosting_path, alert: t(".not_authorized") unless Current.user.super_admin?
    end

    def sync_auto_sync_scheduler!
      AutoSyncScheduler.sync!
    rescue StandardError => error
      Rails.logger.error("[AutoSyncScheduler] Failed to sync scheduler: #{error.message}")
      Rails.logger.error(error.backtrace.join("\n"))
      flash[:alert] = t(".scheduler_sync_failed")
    end

    def sync_market_data_scheduler!
      MarketDataScheduler.sync!
    rescue StandardError => error
      Rails.logger.error("[MarketDataScheduler] Failed to sync scheduler: #{error.message}")
      Rails.logger.error(error.backtrace.join("\n"))
      MarketDataScheduler.capture_sync_failure(error, source: self.class.name, user: Current.user)
      flash[:alert] = t(".scheduler_sync_failed")
    end

    # The contact URI that push services use to reach the operator. Prefer the
    # instance's own HTTPS URL; plain-HTTP installs fall back to the admin's email.
    def default_web_push_subject
      base = URI.parse(request.base_url)
      return base.to_s if base.is_a?(URI::HTTPS) && base.host.present?

      "mailto:#{Current.user.email}"
    end

    def update_web_push_settings
      new_public = web_push_pending_value(:web_push_vapid_public_key, env_var: "WEB_PUSH_VAPID_PUBLIC_KEY")
      new_private = web_push_pending_value(:web_push_vapid_private_key, env_var: "WEB_PUSH_VAPID_PRIVATE_KEY", masked: true)
      new_subject = web_push_pending_value(:web_push_vapid_subject, env_var: "WEB_PUSH_VAPID_SUBJECT")
      return if new_public == :skip && new_private == :skip && new_subject == :skip

      if new_subject != :skip && new_subject.present? && !WebPush::Client.valid_subject?(new_subject)
        raise Setting::ValidationError, t(".web_push_subject_invalid")
      end

      # Serialize key validation and writes with generation and other edits.
      # Without the shared transaction lock, a concurrent regeneration could
      # replace the public key after validation but before this save commits.
      Setting.transaction do
        lock_web_push_settings!

        # Ignore an existing mismatch during unrelated settings edits. Validate
        # only when this request changes either key, and compare the same
        # environment-over-setting values WebPush::Client will use.
        key_changed = new_public != :skip || new_private != :skip
        if key_changed
          effective_public = ENV["WEB_PUSH_VAPID_PUBLIC_KEY"].presence ||
                             (new_public == :skip ? uncached_web_push_setting(:web_push_vapid_public_key) : new_public)
          effective_private = ENV["WEB_PUSH_VAPID_PRIVATE_KEY"].presence ||
                              (new_private == :skip ? uncached_web_push_setting(:web_push_vapid_private_key) : new_private)
          derived_public = web_push_derived_public_key(effective_private) if effective_private.present?

          if effective_private.present? && derived_public.nil?
            raise Setting::ValidationError, t(".web_push_private_key_invalid")
          end
          if effective_public.present? && effective_private.present? &&
             derived_public != effective_public.to_s.sub(/=?\z/, "")
            raise Setting::ValidationError, t(".web_push_key_mismatch")
          end
        end

        Setting.web_push_vapid_public_key = new_public unless new_public == :skip
        Setting.web_push_vapid_subject = new_subject unless new_subject == :skip
        Setting.web_push_vapid_private_key = new_private unless new_private == :skip
      end
    end

    # rails-settings-cached reads declared fields from a shared cache that is
    # invalidated after commit. While holding the VAPID advisory lock, use the
    # database row itself so validation cannot see a prior writer's cached pair.
    def uncached_web_push_setting(key)
      value = Setting.uncached { Setting.unscoped.find_by(var: key.to_s)&.value }
      key == :web_push_vapid_private_key ? Setting.send(:decrypt_setting, value) : value
    end

    # A transaction-scoped lock shared by key edits and regeneration keeps
    # validation and persistence atomic even when settings rows do not exist yet.
    def lock_web_push_settings!
      Setting.connection.select_value("SELECT pg_advisory_xact_lock(hashtext('sure:web-push-vapid-settings'))")
    end

    # The value a web push field should be written with, or :skip when the
    # submission leaves the stored value alone: param absent, locked by its
    # ENV var, the masked placeholder, or unchanged from what the form was
    # rendered with (a stale tab must not overwrite or blank a value set
    # since). "********" is the placeholder rendered for an existing
    # encrypted key; a blank that differs from it is an intentional clear.
    def web_push_pending_value(param_key, env_var:, masked: false)
      return :skip unless hosting_params.key?(param_key) && ENV[env_var].blank?
      value = hosting_params[param_key].to_s.strip
      return :skip if masked && value == "********"

      rendered_key = :"#{param_key}_rendered"
      if hosting_params.key?(rendered_key)
        return :skip if value.presence == hosting_params[rendered_key].to_s.strip.presence
      end

      value.presence
    end

    # The base64url p256 public key derived from a base64url private key,
    # padding stripped; nil when the private key is malformed, which the pair
    # check treats as not matching.
    def web_push_derived_public_key(private_key)
      group = OpenSSL::PKey::EC::Group.new("prime256v1")
      decoded = Base64.urlsafe_decode64(private_key.to_s)
      return nil if decoded.bytesize > 32

      scalar = OpenSSL::BN.new(decoded, 2)
      return nil if scalar.zero? || scalar >= group.order

      point = group.generator.mul(scalar)
      Base64.urlsafe_encode64(point.to_octet_string(:uncompressed), padding: false)
    rescue ArgumentError, OpenSSL::PKey::EC::Error, OpenSSL::BNError
      nil
    end

    def update_encrypted_setting(param_key)
      return unless hosting_params.key?(param_key)
      value = hosting_params[param_key].to_s.strip

      # "********" is the masked placeholder rendered for an existing key; it
      # means "leave the stored value untouched". A blank submission, however,
      # is an explicit request to clear the key, so persist nil in that case.
      return if value == "********"

      Setting.public_send(:"#{param_key}=", value.presence)
    end

    def current_user_timezone
      Current.family&.timezone.presence || "UTC"
    end

    # A cache clear can only reload rates and prices when a provider is configured
    def market_data_provider_configured?
      ExchangeRate.configured_provider.present? || Security.provider.present?
    end
end
