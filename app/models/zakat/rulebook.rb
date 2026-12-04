# Loads the zakat rule catalog and madhab profiles from config/zakat. Every
# ruling the engine applies is looked up here, so a receipt line can always
# name its rule and sources.
class Zakat::Rulebook
  RULES_PATH = Rails.root.join("config/zakat/rules.yml")
  PROFILES_PATH = Rails.root.join("config/zakat/profiles.yml")

  Error = Class.new(StandardError)

  Source = Data.define(:key, :title, :url)

  Rule = Data.define(:id, :topic, :option, :titles, :rulings, :held_by, :source_keys, :verified) do
    def title(locale = "en") = Zakat::Rulebook.localize(titles, locale)
    def ruling(locale = "en") = Zakat::Rulebook.localize(rulings, locale)
    def verified? = verified
    def sources = source_keys.map { |key| Zakat::Rulebook.instance.source(key) }

    def as_json(*)
      {
        id: id,
        topic: topic,
        option: option,
        title: title,
        ruling: ruling,
        held_by: held_by,
        verified: verified?,
        sources: sources.map { |s| { title: s.title, url: s.url } }
      }
    end
  end

  class << self
    def instance
      # Reload in development so editing the YAML is picked up without a restart.
      @instance = nil if Rails.env.development?
      @instance ||= new
    end

    def localize(hash, locale)
      return hash.to_s unless hash.is_a?(Hash)
      hash[locale.to_s].presence || hash["en"].to_s
    end
  end

  attr_reader :topics, :profiles

  def initialize(rules: YAML.load_file(RULES_PATH), profiles: YAML.load_file(PROFILES_PATH))
    @raw_topics = rules.fetch("topics")
    @sources = rules.fetch("sources").to_h do |key, attrs|
      [ key, Source.new(key: key, title: attrs.fetch("title"), url: attrs.fetch("url")) ]
    end
    @profiles = profiles
    @rules_by_id = {}
    @topics = build_topics
  end

  def topic_keys
    topics.keys
  end

  def topic_label(topic, locale = "en")
    self.class.localize(@raw_topics.fetch(topic.to_s).fetch("label"), locale)
  end

  def options_for(topic)
    topics.fetch(topic.to_s) { raise Error, "Unknown zakat topic #{topic}" }.keys
  end

  def rule_for(topic, option)
    topics.dig(topic.to_s, option.to_s) or raise Error, "Unknown option #{option} for zakat topic #{topic}"
  end

  def rule(id)
    @rules_by_id.fetch(id.to_s) { raise Error, "Unknown zakat rule #{id}" }
  end

  def rules
    @rules_by_id.values
  end

  def source(key)
    @sources.fetch(key.to_s) { raise Error, "Unknown zakat source #{key}" }
  end

  def sources
    @sources.values
  end

  def madhabs
    profiles.keys
  end

  def profile_definition(madhab)
    profiles.fetch(madhab.to_s) { raise Error, "Unknown madhab #{madhab}" }
  end

  def madhab_label(madhab, locale = "en")
    self.class.localize(profile_definition(madhab).fetch("label"), locale)
  end

  # Topics whose rulings vary between madhabs; the lens highlights these.
  def contested_topics
    topic_keys.select do |topic|
      madhabs.map { |m| profile_definition(m).dig("settings", topic) }.uniq.size > 1
    end
  end

  # The full catalog as served by the rules page and the API.
  def catalog_json
    {
      topics: topic_keys.map do |topic|
        { topic: topic, label: topic_label(topic), options: options_for(topic).map { |option| rule_for(topic, option).as_json } }
      end,
      profiles: madhabs.map { |madhab| Zakat::Profile.new(madhab: madhab, rulebook: self).as_json },
      contested_topics: contested_topics
    }
  end

  private
    def build_topics
      @raw_topics.to_h do |topic, definition|
        options = definition.fetch("options").to_h do |option, attrs|
          rule = Rule.new(
            id: attrs.fetch("id"),
            topic: topic,
            option: option,
            titles: attrs.fetch("title"),
            rulings: attrs.fetch("ruling"),
            held_by: Array(attrs["held_by"]),
            source_keys: Array(attrs["sources"]),
            verified: attrs.fetch("verified", true)
          )
          raise Error, "Duplicate zakat rule id #{rule.id}" if @rules_by_id.key?(rule.id)

          @rules_by_id[rule.id] = rule
          [ option, rule ]
        end
        [ topic, options ]
      end
    end
end
