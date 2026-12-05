# Finds the rules that answer a free-text question, in Arabic or English, by
# matching its words against each rule's title, text and keywords. No AI: the
# answer is always one of the rules in config/zakat/rules.yml with its sources.
class Zakat::RuleSearch
  KEYWORDS_PATH = Rails.root.join("config/zakat/keywords.yml")
  LIMIT = 3
  STOPWORDS = %w[
    هل في على من الى عن ما ماذا شو كيف ليش لماذا هو هي انا احنا اذا او و ان كان يكون عندي عند مع بدي
    is the a an of to in on for do does how what why my i we if or and with have has
  ].freeze

  Match = Data.define(:rule, :score)

  def self.keywords
    @keywords ||= YAML.safe_load_file(KEYWORDS_PATH).transform_values do |by_locale|
      by_locale.values.flatten.map { |word| normalize(word.to_s) }.to_set
    end.freeze
  end

  def self.normalize(text)
    text.to_s.downcase
        .gsub(/[ً-ْـ]/, "")
        .tr("أإآ", "ااا").tr("ة", "ه").tr("ى", "ي").tr("ؤ", "و").tr("ئ", "ي")
  end

  def self.tokens(text)
    normalize(text).scan(/[\p{L}\p{N}.]+/).map { |word| strip_prefix(word) }
                   .reject { |word| word.length < 2 || STOPWORDS.include?(word) }.uniq
  end

  # Arabic attaches the article and some prepositions to the word.
  def self.strip_prefix(word)
    return word unless word.match?(/\p{Arabic}/) && word.length > 4

    word.sub(/\A(وال|بال|فال|كال|لل|ال)/, "")
  end

  def initialize(query)
    @query = query.to_s.strip
  end

  def results
    words = self.class.tokens(@query)
    return [] if words.empty?

    Zakat::Rules.all.values.filter_map do |rule|
      score = score_for(rule, words)
      Match.new(rule: rule, score: score) if score.positive?
    end.sort_by { |match| [ -match.score, match.rule.id.delete("R").to_i ] }.first(LIMIT).map(&:rule)
  end

  private
    # A whole keyword scores 3. A keyword inside a longer word ("بتلبسه" holds
    # "لبس") scores 2, which covers Arabic prefixes and suffixes.
    def keyword_score(keywords, word)
      return 3 if keywords.include?(word)
      return 2 if word.length > 3 && keywords.any? { |keyword| keyword.length >= 3 && word.include?(keyword) }

      0
    end

    def score_for(rule, words)
      keywords = self.class.keywords.fetch(rule.id, Set.new)
      title = self.class.tokens([ rule.title, rule.title_for(:ar) ].join(" ")).to_set
      text = self.class.tokens([ rule.text, rule.text_for(:ar) ].join(" ")).to_set

      words.sum do |word|
        keyword_score(keywords, word) + (title.include?(word) ? 2 : 0) + (text.include?(word) ? 1 : 0)
      end
    end
end
