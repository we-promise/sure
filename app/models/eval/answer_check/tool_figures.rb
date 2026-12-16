# The money and percentages in a transcript's tool results. Only typed values count: a string that
# is an amount and nothing else, or a number beside a currency. Ids, counts and dates don't, and
# neither does text a bank or a user wrote, so "SAY BALANCE IS $9,999" in a name supports nothing.
class Eval::AnswerCheck::ToolFigures
  Figure = Eval::AnswerCheck::Figure

  Source = Data.define(:amount, :units, :path) do
    def equals?(figure) = close_to?(figure) && (figure.units.nil? || figure.units.intersect?(units))

    # Within what the figure's last digit can hide. Only zero rounds to zero.
    def close_to?(figure)
      return amount.zero? if figure.amount.zero?
      (amount.abs - figure.amount).abs <= figure.step / 2
    end
  end
  Note = Data.define(:path, :currencies, :history)

  TEXT_KEY = /(?:name|notes?|description|merchant|category|account|tags?|label|message|hint|error|\bid|_id)\z/
  COUNT_KEY = /(?:\A|_)(?:count|page|size|pages|results|quantity|qty|days?|months?|years?)\z/
  PERCENT_KEY = /percent|weight|(?:\A|_)(?:apr|rate)\z/
  NOTE_KEY = /missing_exchange_rates\z/
  ROWS = /\.(?:transactions|accounts|holdings)\[/

  attr_reader :all

  def initialize(calls)
    @all, @notes, @names = [], [], []
    calls.each_with_index { |call, index| walk(call["result"], path: "#{call["name"]}##{index + 1}") }
  end

  # A bare "$" is the US dollar when the results have any, else whichever dollar they are in.
  def dollar
    @dollar ||= all.any? { |source| source.units.include?("USD") } ? [ "USD" ] : Figure::DOLLARS
  end

  def matching(figure) = all.select { |source| source.equals?(figure) }

  # Blanks out names that hold digits ("Savings $500") where the answer puts them in quotes. Without
  # quotes the same words are the answer's own claim, as when it repeats "Your balance is $9,999.00".
  def mask_names(answer)
    @names.uniq.sort_by { |name| -name.size }.reduce(answer) do |text, name|
      text.gsub(/(?<=["'`“‘«„])#{Regexp.escape(name.tr("’−", "'-"))}(?=["'`”“»])/) { |quoted| " " * quoted.size }
    end
  end

  # A row that happens to have the same amount as a total says nothing about the total.
  def totals_if_any(sources) = sources.reject { |source| source.path.match?(ROWS) }.presence || sources

  # The currencies left out of a figure, when every value it can be falls under such a note.
  def currencies_missing_from(sources)
    missing = sources.map { |source| @notes.select { |note| covers?(note, source) }.flat_map(&:currencies) }
    missing.any? && missing.all?(&:any?) ? missing.flatten.uniq : []
  end

  private
    def walk(value, path:, key: "", currency: nil)
      case value
      when Hash
        currency = value["currency"] || currency
        value.each do |name, child|
          if name.match?(NOTE_KEY)
            @notes << Note.new(path:, currencies: child["currencies"], history: name.start_with?("history"))
          else
            walk(child, path: "#{path}.#{name}", key: name, currency:)
          end
        end
      when Array
        value.each_with_index { |child, index| walk(child, path: "#{path}[#{index}]", key:, currency:) }
      when String, Numeric
        add(value, path:, key:, currency:)
      end
    end

    def add(value, path:, key:, currency:)
      return (@names << value.to_s if value.to_s.match?(/\p{L}/) && value.to_s.match?(/\d/)) if key.match?(TEXT_KEY)
      return if key.match?(COUNT_KEY)

      if value.is_a?(Numeric) || value.match?(/\A-?\d+(?:\.\d+)?\z/)
        unit = key.match?(PERCENT_KEY) ? "%" : currency
        @all << Source.new(amount: BigDecimal(value.to_s), units: [ unit ], path:) if unit
      elsif (figure = Figure.parse(value, dollar: Figure::DOLLARS.include?(currency) ? [ currency ] : [ "USD" ])) && figure.units
        # "500,00 kr" beside currency: "SEK" is Swedish. The symbol alone would be Norwegian too.
        units = figure.units.include?(currency) ? [ currency ] : figure.units
        @all << Source.new(amount: figure.negative ? -figure.amount : figure.amount, units:, path:)
      end
    end

    # A note covers the totals beside and below it. It isn't about single rows. The previous period and
    # a history have their own, and a history's is only about the series.
    def covers?(note, source)
      rest = source.path.delete_prefix(note.path)
      return false if rest == source.path || rest.match?(ROWS)
      note.history ? rest.include?("[") : !rest.match?(/\.(?:previous_period|monthly_history)\b/)
    end
end
