# The single list of right-to-left languages. The server decides direction here;
# JavaScript reads the result from <html dir>.
module TextDirection
  RTL_LANGUAGES = %w[ar fa he ug ur].freeze

  class << self
    def rtl?(locale = I18n.locale)
      RTL_LANGUAGES.include?(locale.to_s.split("-").first)
    end

    # The value for an HTML `dir` attribute.
    def of(locale = I18n.locale)
      rtl?(locale) ? "rtl" : "ltr"
    end

    # U+200E LEFT-TO-RIGHT MARK in right-to-left, nil otherwise. Goes ahead of a
    # signed number that `Money.bidi_isolate` can't wrap whole, such as one
    # whose "%" sits in the translation.
    def ltr_mark
      "\u200E" if rtl?
    end
  end
end
