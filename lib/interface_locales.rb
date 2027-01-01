# frozen_string_literal: true

module InterfaceLocales
  # Locales with complete/extensive translations
  SUPPORTED = [
    "en",   # English
    "fr",   # French
    "de",   # German
    "es",   # Spanish
    "it",   # Italian
    "tr",   # Turkish
    "da",   # Danish
    "nb",   # Norwegian Bokmål
    "ca",   # Catalan
    "ro",   # Romanian
    "ru",   # Russian
    "pl",   # Polish
    "pt-PT", # Portuguese (Portugal)
    "pt-BR", # Brazilian Portuguese
    "zh-CN", # Chinese (Simplified)
    "zh-TW",  # Chinese (Traditional)
    "nl",   # Dutch
    "hu",   # Hungarian
    "vi",   # Vietnamese
    "uk",   # Ukrainian
    "id"    # Indonesian
  ].freeze

  # Keep import formats and names used to match saved data. See the restricted
  # boot test for the translation keys that must survive file moves.
  RETAINED_PATHS = %w[defaults/ models/category/ views/transactions/].freeze

  def self.parse(value)
    requested = value.to_s.split(",").map { |code| code.strip.tr("_", "-").downcase }.reject(&:empty?)
    return if requested.empty?

    selected = SUPPORTED.select { |code| requested.include?(code.downcase) }
    if block_given?
      ignored = requested.uniq - selected.map(&:downcase)
      yield ignored if ignored.any?
    end
    return if selected.empty?

    ([ "en" ] | selected).map(&:to_sym).freeze
  end

  def self.available
    Rails.configuration.x.interface_locales || I18n.available_locales
  end

  def self.enabled?(locale)
    locale.present? && available.include?(locale.to_sym)
  end

  def self.resolve(*locales)
    locales.find { |locale| enabled?(locale) }&.to_sym || I18n.default_locale
  end

  # A stored preference can outlive the setting. It must not block unrelated
  # updates, but a new preference must be one of the enabled languages.
  def self.valid_for(record)
    return available.map(&:name) if record.will_save_change_to_locale?

    I18n.available_locales.map(&:name)
  end

  def self.excluded_files(directory, locales)
    enabled = locales.map(&:to_s)
    Dir.glob("**/*.yml", base: directory).reject do |file|
      file.start_with?(*RETAINED_PATHS) ||
        enabled.include?(File.basename(file, ".yml").split(".").last)
    end
  end
end
