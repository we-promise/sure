# frozen_string_literal: true

require "digest"

class CoverflexItemsController < ProviderItemsController
  def create
    attributes = login_params
    session_blob = authenticate(attributes)
    return unless session_blob

    item = Current.family.coverflex_items.create!(
      name: attributes[:name].presence || t("coverflex_items.default_connection_name"),
      email: attributes[:email],
      session_blob: session_blob
    )
    item.sync_later
    redirect_to accounts_path, notice: t("coverflex_items.create.success"), status: :see_other
  rescue Provider::Coverflex::OtpRequiredError
    @coverflex_login_otp_required = true
    render_provider_panel("coverflex", alert: t("coverflex_items.create.otp_required"), new_item: retry_item(attributes))
  rescue Provider::Coverflex::AuthenticationError => e
    capture_sign_in_failure(e)
    render_provider_panel("coverflex", alert: t("coverflex_items.create.authentication_failed"), new_item: retry_item(attributes))
  rescue Provider::Coverflex::Error => e
    capture_sign_in_failure(e)
    render_provider_panel("coverflex", alert: t("coverflex_items.create.connection_failed"), new_item: retry_item(attributes))
  rescue ActiveRecord::RecordInvalid => e
    render_provider_panel("coverflex", alert: e.record.errors.full_messages.join(", "))
  end

  def update
    return update_history_authorization if params[:history_action].present?

    attributes = login_params

    if attributes[:password].present?
      saved = @coverflex_item.with_session_lock(wait: false) do
        raise CoverflexItem::SessionBusyError, "Coverflex connection is syncing" if @coverflex_item.syncing?

        session_blob = authenticate(
          attributes,
          fallback_email: @coverflex_item.email,
          stored_session_blob: @coverflex_item.session_blob
        )
        return unless session_blob

        @coverflex_item.update_session(
          name: attributes[:name],
          email: attributes[:email].presence || @coverflex_item.email,
          session_blob: session_blob,
          status: :good
        )
      end
    else
      return render_reconnect_error(attributes, alert: t("coverflex_items.update.password_required")) if attributes[:otp].present?
      if attributes[:email].present? && attributes[:email] != @coverflex_item.email
        return render_reconnect_error(attributes, alert: t("coverflex_items.update.password_required"))
      end

      saved = @coverflex_item.update(name: attributes[:name])
    end

    if saved
      @coverflex_item.sync_later if attributes[:password].present? && !@coverflex_item.syncing?
      render_provider_panel("coverflex", notice: t("coverflex_items.update.success"))
    else
      render_provider_panel("coverflex", alert: @coverflex_item.errors.full_messages.join(", "))
    end
  rescue Provider::Coverflex::OtpRequiredError
    @coverflex_reconnect_otp_item_id = @coverflex_item.id
    render_reconnect_error(attributes, alert: t("coverflex_items.update.otp_required"))
  rescue CoverflexItem::SessionBusyError
    render_reconnect_error(attributes, alert: t("coverflex_items.update.sync_in_progress"))
  rescue Provider::Coverflex::AuthenticationError => e
    capture_sign_in_failure(e, coverflex_item: @coverflex_item)
    render_reconnect_error(attributes, alert: t("coverflex_items.update.authentication_failed"))
  rescue Provider::Coverflex::Error => e
    capture_sign_in_failure(e, coverflex_item: @coverflex_item)
    render_reconnect_error(attributes, alert: t("coverflex_items.update.connection_failed"))
  end

  private

    def render_reconnect_error(attributes, alert:)
      @coverflex_reconnect_item_id = @coverflex_item.id
      @coverflex_reconnect_email = attributes[:email]
      @coverflex_expanded_item_id = @coverflex_item.id
      render_provider_panel("coverflex", alert: alert)
    end

    # Error messages are built by Provider::Coverflex and never include credentials or tokens.
    def capture_sign_in_failure(error, coverflex_item: nil)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: error.is_a?(Provider::Coverflex::AuthenticationError) ? "warn" : "error",
        message: "Coverflex sign-in failed",
        source: self.class.name,
        provider_key: "coverflex",
        family: Current.family,
        metadata: { coverflex_item_id: coverflex_item&.id, error_class: error.class.name, error_message: error.message }.compact
      )
    end

    def item_params
      login_params
    end

    def login_params
      params.require(:coverflex_item).permit(:name, :email, :password, :otp, :history_otp)
    end

    def update_history_authorization
      @coverflex_history_item_id = @coverflex_item.id
      return render_provider_panel("coverflex", alert: t("coverflex_items.history.sync_in_progress")) if @coverflex_item.syncing?

      case params[:history_action]
      when "request"
        @coverflex_item.request_history_authorization!
        if @coverflex_item.history_verification_pending?
          return render_provider_panel("coverflex", notice: t("coverflex_items.history.code_sent"))
        end
      when "verify"
        @coverflex_item.verify_history_otp!(login_params[:history_otp])
      else
        return head :bad_request
      end

      @coverflex_item.sync_later
      render_provider_panel("coverflex", notice: t("coverflex_items.history.sync_started"))
    rescue CoverflexItem::SessionBusyError
      render_provider_panel("coverflex", alert: t("coverflex_items.history.sync_in_progress"))
    rescue Provider::Coverflex::HistoryVerificationError => e
      capture_sign_in_failure(e, coverflex_item: @coverflex_item)
      render_provider_panel("coverflex", alert: t("coverflex_items.history.invalid_code"))
    rescue Provider::Coverflex::Error => e
      capture_sign_in_failure(e, coverflex_item: @coverflex_item)
      render_provider_panel("coverflex", alert: t("coverflex_items.history.connection_failed"))
    end

    # Rebuilds the connect form after a failed sign-in without carrying the password or code.
    def retry_item(attributes)
      Current.family.coverflex_items.build(
        name: attributes[:name].presence || t("coverflex_items.default_connection_name"),
        email: attributes[:email]
      )
    end

    def authenticate(attributes, fallback_email: nil, stored_session_blob: nil)
      email = attributes[:email].presence || fallback_email
      password = attributes[:password].to_s
      if email.blank? || password.blank?
        render_provider_panel("coverflex", alert: t("coverflex_items.create.credentials_required"))
        return nil
      end

      email_digest = Digest::SHA256.hexdigest(email.strip.downcase)
      challenge = session[:coverflex_login_challenge]
      pending = challenge.is_a?(Hash) && challenge["email_digest"] == email_digest && challenge["expires_at"].to_i > Time.current.to_i
      raise Provider::Coverflex::OtpRequiredError, "Coverflex requires the pending SMS code" if attributes[:otp].blank? && pending

      stored_session_blob = nil if fallback_email.present? && email.strip.downcase != fallback_email.strip.downcase
      blob = Provider::Coverflex.authenticate(
        email: email,
        password: password,
        otp: attributes[:otp],
        session_blob: stored_session_blob
      )
      session.delete(:coverflex_login_challenge)
      blob
    rescue Provider::Coverflex::OtpRequiredError
      session[:coverflex_login_challenge] = { "email_digest" => email_digest, "expires_at" => 10.minutes.from_now.to_i } unless pending
      raise
    end
end
