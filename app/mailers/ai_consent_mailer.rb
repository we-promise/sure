# Tells a household member that a family admin turned on AI features that send their transactions
# without anyone asking, and what each one sends.
class AiConsentMailer < ApplicationMailer
  def background_turned_on
    @user = params[:user]
    @by = params[:by]
    @keys = params[:keys].map(&:to_sym)

    I18n.with_locale(@user.locale.presence || @user.family.locale.presence || I18n.default_locale) do
      @settings_url = settings_preferences_url(anchor: "ai")
      mail(to: @user.email, subject: t(".subject", product_name: product_name))
    end
  end
end
