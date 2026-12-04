# Zakat pages are Arabic and right-to-left by default, whatever language the
# rest of Sure is in. ?lang=en (or ?lang=ar) switches and is remembered in the
# session, so a reviewer can read the same pages in English.
module ZakatLocale
  extend ActiveSupport::Concern

  LANGUAGES = %w[ar en].freeze
  DEFAULT_LANGUAGE = "ar"

  included do
    around_action :use_zakat_locale
    helper_method :zakat_dir, :zakat_other_language
  end

  private
    def use_zakat_locale(&action)
      session[:zakat_lang] = params[:lang] if LANGUAGES.include?(params[:lang])
      I18n.with_locale(session[:zakat_lang].presence_in(LANGUAGES) || DEFAULT_LANGUAGE, &action)
    end

    def zakat_dir
      I18n.locale == :ar ? "rtl" : "ltr"
    end

    def zakat_other_language
      I18n.locale == :ar ? "en" : "ar"
    end
end
