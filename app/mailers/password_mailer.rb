# Tokens are generated here because mailer params are serialized into the
# delivery job's arguments, which are logged.
class PasswordMailer < ApplicationMailer
  def password_reset
    @user = params[:user]
    @reset_url = edit_password_reset_url(token: reset_token)

    mail to: @user.email, subject: t(".subject", product_name: product_name)
  end

  # Same email as password_reset, but the link opens the mobile app.
  def mobile_password_reset
    @user = params[:user]
    @reset_url = mobile_redirect_password_reset_url(token: reset_token)

    mail to: @user.email,
         subject: t("password_mailer.password_reset.subject", product_name: product_name),
         template_name: "password_reset"
  end

  private
    def reset_token
      @user.generate_token_for(:password_reset)
    end
end
