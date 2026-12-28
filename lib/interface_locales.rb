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

  def self.parse(value)
    requested = value.to_s.split(",").map { |code| code.strip.tr("_", "-").downcase }.reject(&:empty?)
    return if requested.empty?

    selected = SUPPORTED.select { |code| requested.include?(code.downcase) }
    return if selected.empty?

    ([ "en" ] | selected).map(&:to_sym).freeze
  end

  def self.available
    Rails.configuration.x.interface_locales || I18n.available_locales
  end

  # A stored preference can outlive the setting. It must not block unrelated
  # updates, but a new preference must be one of the enabled languages.
  def self.valid_for(record)
    return available.map(&:name) if record.will_save_change_to_locale?

    @all_codes ||= I18n.available_locales.map(&:name).freeze
  end

  # Keep date and number formats for imports, and the names used to
  # recognize existing categories and entries in any language.
  def self.excluded_files(directory, locales)
    enabled = locales.map(&:to_s)
    Dir.glob("**/*.yml", base: directory).reject do |file|
      file.start_with?("defaults/", "models/category/", "views/transactions/") ||
        enabled.include?(File.basename(file, ".yml").split(".").last)
    end
  end
end
