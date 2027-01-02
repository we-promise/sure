# frozen_string_literal: true

class AuthConfig
  class << self
    def local_login_enabled?
      # Default to true if not configured to preserve existing behavior.
      value = Rails.configuration.x.auth.local_login_enabled
      value.nil? ? true : !!value
    end

    def local_admin_override_enabled?
      !!Rails.configuration.x.auth.local_admin_override_enabled
    end

    # Whether a registered passkey may be used to sign in on its own, skipping
    # both the password and the TOTP step. Defaults to true when unconfigured.
    def passkey_login_enabled?
      value = Rails.configuration.x.auth.passkey_login_enabled
      value.nil? ? true : !!value
    end

    # When the local login form should be visible on the login page.
    # - true when local login is enabled for everyone
    # - true when admin override is enabled (super-admin only backend guard)
    # - false only in pure SSO-only mode
    def local_login_form_visible?
      local_login_enabled? || local_admin_override_enabled?
    end

    # When password-related features (e.g., password reset link) should be
    # visible. These are disabled whenever local login is turned off, even if
    # an admin override is configured.
    def password_features_enabled?
      local_login_enabled?
    end

    # Whether local (email/password) account sign-up is allowed. A new local
    # account could never sign in while local login is off, so sign-up follows
    # the same switch and accounts are created through SSO instead.
    def local_signup_enabled?
      local_login_enabled?
    end

    # Backend check to determine if a given user is allowed to authenticate via
    # local email/password credentials.
    #
    # - If local login is enabled, all users may authenticate locally (even if
    #   the email does not map to a user, preserving existing error semantics).
    # - If local login is disabled but admin override is enabled, only
    #   super-admins may authenticate locally.
    # - If both are disabled, local login is blocked for everyone.
    def local_login_allowed_for?(user)
      # When local login is globally enabled, everyone can attempt to log in
      # and we fall back to invalid credentials for bad email/password combos.
      return true if local_login_enabled?

      # From here on, local login is disabled except for potential overrides.
      return false unless user

      return user.super_admin? if local_admin_override_enabled?

      false
    end

    def jit_link_only?
      Rails.configuration.x.auth.jit_mode.to_s == "link_only"
    end

    def allowed_oidc_domains
      Rails.configuration.x.auth.allowed_oidc_domains || []
    end

    # Returns true if the given email is allowed for JIT SSO account creation
    # under the configured domain restrictions.
    #
    # - If no domains are configured, all emails are allowed (current behavior).
    # - If domains are configured and email is blank, we treat it as not
    #   allowed for creation to avoid silently creating accounts without a
    #   verifiable domain.
    def allowed_oidc_domain?(email)
      domains = allowed_oidc_domains
      return true if domains.empty?

      return false if email.blank?

      domain = email.split("@").last.to_s.downcase
      domains.map(&:downcase).include?(domain)
    end

    # Whether SSO may create a new account (JIT) for this email without a
    # pending invitation. Besides the JIT mode and domain restrictions, a
    # self-hosted instance whose signups are closed or invite-only only lets
    # invited users in: SSO has no invite code to check, so a personal
    # invitation is the only way through.
    def jit_account_creation_allowed?(email)
      return false if jit_link_only?
      return false if Rails.configuration.app_mode.self_hosted? && Setting.onboarding_state.in?(%w[closed invite_only])

      allowed_oidc_domain?(email)
    end

    # Load normalized enabled providers live so cache refreshes take effect without rebooting.
    def sso_providers
      if FeatureFlags.db_sso_providers?
        # Load live DB-backed providers so login paths see provider changes
        # without an app restart; avoid memoizing stale OmniAuth config here.
        # Validate live settings using the same builders as middleware registration,
        # including YAML fallback entries that may have no client credentials.
        registered_providers = Rails.configuration.x.auth.sso_providers || []
        ProviderLoader.load_providers.filter_map do |config|
          registration = OmniauthProviderRegistry.registration_for(config)
          next unless registration

          # Only OIDC routes are dynamic; other strategies still need boot-time registration.
          unless registration.strategy == :openid_connect
            next unless registered_providers.any? do |registered|
              registered = registered.deep_symbolize_keys
              registered[:name].to_s == registration.config[:name].to_s &&
                registered[:strategy].to_s == registration.strategy.to_s
            end
          end

          registration.config
        end
      else
        Rails.configuration.x.auth.sso_providers || []
      end
    end

    # Display fields shared by the web buttons and the mobile provider list.
    def sso_provider_display(provider)
      id = provider[:id].to_s
      name = provider[:name].to_s
      is_google = id == "google" || provider[:strategy].to_s == "google_oauth2"
      default_label = if is_google
        I18n.t("sessions.new.google_auth_connect")
      elsif id.present?
        I18n.t("sessions.new.#{id}", default: name.titleize)
      else
        name.titleize
      end

      { name: name, is_google: is_google, label: provider[:label].presence || default_label }
    end
  end
end
