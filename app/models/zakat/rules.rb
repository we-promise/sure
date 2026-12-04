class Zakat::Rules
  Rule = Data.define(:id, :title, :text, :madhab_scope, :status, :sources, :translations) do
    def title_for(locale = I18n.locale) = translations.dig(locale.to_s, "title") || title
    def text_for(locale = I18n.locale) = translations.dig(locale.to_s, "text") || text
  end
  Source = Data.define(:name, :ref, :url)

  PATH = Rails.root.join("config/zakat/rules.yml")
  LOCALES = %w[ar].freeze

  class << self
    def all
      @all ||= load_rules(PATH).freeze
    end

    def find(id)
      all.fetch(id.to_s) { raise KeyError, "Unknown zakat rule #{id}" }
    end

    def exists?(id)
      all.key?(id.to_s)
    end

    def load_rules(path)
      YAML.safe_load_file(path).to_h do |id, attrs|
        sources = Array(attrs["sources"]).map do |s|
          Source.new(name: s.fetch("name"), ref: s["ref"], url: s["url"])
        end

        [ id, Rule.new(id: id, title: attrs.fetch("title"), text: attrs.fetch("text"),
                       madhab_scope: attrs.fetch("madhab_scope"), status: attrs.fetch("status"),
                       sources: sources.freeze, translations: attrs.slice(*LOCALES).freeze) ]
      end
    end
  end
end
