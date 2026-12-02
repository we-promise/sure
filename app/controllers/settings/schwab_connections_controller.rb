class Settings::SchwabConnectionsController < ApplicationController
  guard_feature unless: -> { self_hosted? }

  before_action :ensure_instance_settings_manager

  # Sends the administrator to Schwab to sign in and approve market data access.
  def new
    unless connection.configured?
      redirect_to settings_hosting_path, alert: t(".not_configured")
      return
    end

    state = SecureRandom.hex(32)
    session[:schwab_oauth_state] = state

    redirect_to connection.authorize_url(redirect_uri: redirect_uri, state: state), allow_other_host: true
  end

  def destroy
    connection.disconnect!
    redirect_to settings_hosting_path, notice: t(".success")
  end

  def callback
    expected_state = session.delete(:schwab_oauth_state)

    if params[:error].present?
      Rails.logger.warn("Schwab OAuth callback error: #{params[:error]}")
      redirect_to settings_hosting_path, alert: t(".failed")
      return
    end

    unless params[:state].present? && expected_state.present? &&
           ActiveSupport::SecurityUtils.secure_compare(params[:state].to_s, expected_state.to_s)
      redirect_to settings_hosting_path, alert: t(".state_mismatch")
      return
    end

    if params[:code].blank?
      redirect_to settings_hosting_path, alert: t(".failed")
      return
    end

    connection.complete_authorization!(code: params[:code], redirect_uri: redirect_uri)
    redirect_to settings_hosting_path, notice: t(".success")
  rescue Provider::Schwab::Error => e
    Rails.logger.error("Schwab OAuth code exchange failed: #{e.class} - #{e.message}")
    DebugLogEntry.capture(
      category: "provider_auth",
      level: :error,
      message: "Schwab OAuth code exchange failed: #{e.message}",
      source: self.class.name,
      provider_key: "schwab",
      user: Current.user
    )
    redirect_to settings_hosting_path, alert: t(".failed")
  end

  private
    def connection
      @connection ||= Provider::Schwab::Connection.new
    end

    def redirect_uri
      Provider::Schwab::Connection.redirect_uri_override || schwab_callback_url
    end

    def ensure_instance_settings_manager
      redirect_to settings_hosting_path, alert: t("settings.hostings.not_authorized") unless Current.user.manages_instance_settings?
    end
end
