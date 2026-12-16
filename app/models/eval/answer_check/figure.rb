# An amount of money, a percentage or a formatted number as written in a text.
#
# units: the ISO codes its symbol or code can stand for, ["%"], or nil when it has neither.
# step:  what its last written digit counts ("$1.2k" is to the nearest hundred), so a rounded figure
#        matches what it was rounded from and nothing further away.
class Eval::AnswerCheck::Figure < Data.define(:text, :amount, :negative, :units, :step, :position)
  DOLLARS = Money::Currency.all_instances.select { |currency| currency.symbol == "$" }.map(&:iso_code).freeze
  # One-letter symbols (Q, R, K) also read as words and units, so they are kept apart, in LETTERS.
  SYMBOLS = Money::Currency.all_instances.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |currency, symbols|
    symbols[currency.iso_code] << currency.iso_code
    symbols["#{currency.iso_code.first(2)}$"] << currency.iso_code if currency.symbol == "$"
    symbols[currency.symbol] << currency.iso_code unless currency.symbol.blank? || currency.symbol == "$" || currency.symbol.match?(/\A(?:\p{L}|[\d.,\s%-]+)\z/)
  end.freeze

  # They count only right before an amount with two decimals: "R472,37", not "Q1 2026".
  LETTERS = Money::Currency.all_instances.select { |currency| currency.symbol.to_s.match?(/\A\p{L}\z/) }
                           .group_by(&:symbol).transform_values { |currencies| currencies.map(&:iso_code) }.freeze

  # Currencies a reply spells out after the number: "500 euros".
  WORDS = %w[euro pound yen won franc rupee peso krona krone yuan].index_with do |word|
    Money::Currency.all_instances.select { |currency| currency.name.split.last.casecmp?(word) }.map(&:iso_code)
  end.freeze

  CURRENCY = /#{Regexp.union([ *SYMBOLS.keys, "$" ].sort_by { |symbol| -symbol.size })}/
  NUMBER = /\d+(?:(?:[,.'  ]\d{2,3}|(?<!\d{4}) \d{3})(?!\d))*(?:[.,]\d+)?/
  SCALES = { "k" => 1_000, "thousand" => 1_000, "m" => 1_000_000, "million" => 1_000_000, "bn" => 1_000_000_000, "billion" => 1_000_000_000 }.freeze
  PATTERN = /(?<![\p{L}\d.,])(?<sign>-)?(?<before>#{CURRENCY}|(?-i:#{Regexp.union(LETTERS.keys)})(?=-?#{NUMBER}(?<=[.,]\d\d)(?![\d.,]*\d)))?\s?(?<inner_sign>-)?(?<number>#{NUMBER})(?:\s?(?<scale>#{Regexp.union(SCALES.keys)})(?!\p{L}))?(?:\s?(?<after>%|percent\b|(?:dollar|#{WORDS.keys.join("|")})s?\b|#{CURRENCY}(?!\p{L}|\s?\d)))?/i
  DATE = %r{\b\d{1,4}([-/.])\d{1,2}\1\d{1,4}\b}

  class << self
    # dollar: the currencies a bare "$" stands for.
    def scan(text, dollar: DOLLARS)
      text = text.gsub(DATE) { |date| " " * date.size }
      text.to_enum(:scan, PATTERN).filter_map { build($~, dollar) }
    end

    # The figure a text consists of, or nil when it holds anything else.
    def parse(text, dollar:)
      figure = scan(text, dollar:).first
      figure if figure && figure.text == text.strip
    end

    # How a reply can name a currency: its code, its symbol, its name, or the name's last word ("won").
    def currency_words(iso)
      currency = Money::Currency.new(iso)
      words = Regexp.union(iso, currency.name, currency.name.split.last).source
      symbols = SYMBOLS.select { |symbol, isos| isos.include?(iso) && symbol != iso }.keys
      Regexp.union(/\b(?:#{words})s?\b/i, *symbols)
    end

    private
      def build(match, dollar)
        # "$500 CAD": a code says more than the symbol before it.
        symbol = match[:after] && (match[:before].nil? || match[:after].match?(/\A[A-Z]{3}\z/)) ? match[:after] : match[:before]
        number = match[:number]
        units = case symbol
        when nil then nil
        when "%", /\Apercent\z/i then [ "%" ]
        when "$", /\Adollars?\z/i then dollar
        when *LETTERS.keys then LETTERS[symbol]
        # "500 kr." may be Danish, whose symbol has the full stop, or the end of a sentence.
        when /[^.]\.\z/ then SYMBOLS.fetch(symbol) | SYMBOLS.fetch(symbol.chomp("."), [])
        else SYMBOLS.fetch(symbol) { WORDS.fetch(symbol.downcase.delete_suffix("s")) }
        end
        return if units.nil? && !number.match?(/[,.]\d{2,3}\z/)

        whole, decimals = split(number, units)
        scale = SCALES.fetch(match[:scale].to_s.downcase, 1)
        new(text: match[0].strip, amount: BigDecimal("#{whole}.#{decimals.presence || 0}") * scale,
            negative: !!(match[:sign] || match[:inner_sign]), units:, step: BigDecimal(10)**-decimals.size * scale,
            position: match.begin(0) + match[0][/\A\s*/].size)
      end

      # "1,234.56", "1.234,56", "1 234,56" and "1,00,000" all read the same. A lone separator before
      # three digits groups thousands, unless the unit itself has three decimals or more.
      def split(number, units)
        marks = number.scan(/[,.]/)
        decimal = if marks.uniq.size == 2 then marks.last
        elsif marks.size == 1 && (number[/\d+\z/].size != 3 || number.start_with?("0") || fine_unit?(units)) then marks.last
        end
        whole, decimals = decimal ? number.rpartition(decimal).values_at(0, 2) : [ number, "" ]
        [ whole.gsub(/\D/, ""), decimals ]
      end

      def fine_unit?(units) = units == [ "%" ] || (units&.one? && Money::Currency.new(units.first).default_precision >= 3)
  end

  def comparable?(other) = units.nil? || other.units.nil? || units.intersect?(other.units)
end
