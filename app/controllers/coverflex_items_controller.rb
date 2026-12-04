# frozen_string_literal: true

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
    attributes = login_params

    if attributes[:password].present?
      session_blob = authenticate(
        attributes,
        fallback_email: @coverflex_item.email,
        stored_session_blob: @coverflex_item.session_blob
      )
      return unless session_blob

      saved = @coverflex_item.update(
        name: attributes[:name],
        email: attributes[:email].presence || @coverflex_item.email,
        session_blob: session_blob,
        status: :good
      )
    else
      return render_provider_panel("coverflex", alert: t("coverflex_items.update.password_required")) if attributes[:otp].present?
      if attributes[:email].present? && attributes[:email] != @coverflex_item.email
        return render_provider_panel("coverflex", alert: t("coverflex_items.update.password_required"))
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
    render_provider_panel("coverflex", alert: t("coverflex_items.update.otp_required"))
  rescue Provider::Coverflex::AuthenticationError => e
    capture_sign_in_failure(e, coverflex_item: @coverflex_item)
    render_provider_panel("coverflex", alert: t("coverflex_items.update.authentication_failed"))
  rescue Provider::Coverflex::Error => e
    capture_sign_in_failure(e, coverflex_item: @coverflex_item)
    render_provider_panel("coverflex", alert: t("coverflex_items.update.connection_failed"))
  end

  private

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
      params.require(:coverflex_item).permit(:name, :email, :password, :otp)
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
      return render_provider_panel("coverflex", alert: t("coverflex_items.create.credentials_required")) if email.blank? || password.blank?

      Provider::Coverflex.authenticate(
        email: email,
        password: password,
        otp: attributes[:otp],
        session_blob: stored_session_blob
      )
    end
end
