# Tokens are generated here because mailer params are serialized into the
# delivery job's arguments, which are logged.
class PasswordMailer < ApplicationMailer
  def password_reset
    @user = params[:user]
    @reset_url = edit_password_reset_url(token: reset_token)

    mail to: @user.email, subject: t(".subject", product_name: product_name)
  end

  private
    def reset_token
      @user.generate_token_for(:password_reset)
    end
end
