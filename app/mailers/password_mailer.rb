class PasswordMailer < ApplicationMailer
  def password_reset
    @user = params[:user]
    @subject = t(".subject", product_name: product_name)
    @cta = t(".cta")
    @reset_url = edit_password_reset_url(token: @user.generate_token_for(:password_reset))

    mail to: @user.email, subject: @subject
  end
end
