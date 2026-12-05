# Official fatwa bodies from config/zakat/fatwa_bodies.yml. The app sends
# questions its rules do not cover to these bodies; it never answers them itself.
class Zakat::FatwaBodies
  Body = Data.define(:key, :name, :name_ar, :url, :phone, :phone_display) do
    def name_for(locale = I18n.locale) = locale.to_s == "ar" ? name_ar : name
  end

  PATH = Rails.root.join("config/zakat/fatwa_bodies.yml")

  class << self
    def all
      @all ||= YAML.safe_load_file(PATH).map do |key, attrs|
        Body.new(key: key, name: attrs.fetch("name"), name_ar: attrs.fetch("name_ar"), url: attrs.fetch("url"),
                 phone: attrs["phone"], phone_display: attrs["phone_display"])
      end.freeze
    end
  end
end
