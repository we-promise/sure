class PasswordResetsController < ApplicationController
  skip_authentication

  layout "auth"

  before_action :ensure_password_resets_enabled
  before_action :set_user_by_token, only: %i[edit update]

  def new
  end

  def create
    if (user = User.find_by_email_with_legacy_fallback(params[:email]))
      # Security: Block password reset for SSO-only users.
      # These users have no local password and must authenticate via SSO.
      unless user.sso_only?
        PasswordMailer.with(user: user).password_reset.deliver_later
      end
    end

    # Always redirect to pending step to prevent email enumeration
    redirect_to new_password_reset_path(step: "pending")
  end

  def edit
    @user = User.new
  end

  def update
    result = User::PasswordReset.new(
      token: params[:token],
      password: password_params[:password],
      password_confirmation: password_params[:password_confirmation],
      request: request
    ).call

    case result.status
    when :ok
      redirect_to new_session_path, notice: t(".success")
    when :sso_only
      # Security: SSO-only users must not gain a local password, even if they
      # somehow hold a reset token.
      redirect_to new_session_path, alert: t("password_resets.sso_only_user")
    when :invalid_token
      redirect_to_invalid_token
    else
      @user = result.user
      render :edit, status: :unprocessable_entity
    end
  rescue ActiveRecord::ActiveRecordError
    render :edit, status: :unprocessable_entity
  end

  # The emailed link must be https, so this page forwards it to the mobile app's
  # custom scheme. Analytics stays off because the URL contains the reset token.
  def mobile_redirect
    @skip_analytics = true
    @deep_link = "sureapp://password-reset?#{{ token: params[:token].to_s }.to_query}"
  end

  private

    def ensure_password_resets_enabled
      return if AuthConfig.password_features_enabled?

      redirect_to new_session_path, alert: t("password_resets.disabled")
    end

    def set_user_by_token
      token = params[:token]
      @user = User.find_by_token_for(:password_reset, token) if token.is_a?(String)
      redirect_to_invalid_token unless @user.present?
    end

    def redirect_to_invalid_token
      redirect_to new_password_reset_path, alert: t("password_resets.update.invalid_token")
    end

    def password_params
      params.require(:user).permit(:password, :password_confirmation)
    end
end
