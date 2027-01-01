require "csv"

# Imports vests from a CSV, one row per vest. A row's grant ID says which grant
# it is about, and nothing else does: no grant is found by its ticker, type or date.
# Headers are matched loosely (case, spaces and common synonyms).
#
# Importing a file again updates the same vests: a value in the file replaces what
# is there, and an empty one leaves it. A saved grant's ticker, type and date are
# only changed on the grant itself, so a row that gives others is reported.
# Nothing is guessed: a row that can be read two ways, or that doesn't agree with
# another about the same grant or vest, is reported. A row that is reported changes
# nothing, and the other rows still import.
class EquityGrant::CsvImport
  # What the person can fix in the file, in their words.
  Error = Class.new(StandardError)
  Result = Data.define(:imported, :skipped, :errors)
  # What a row gives, by our names, whether it has a vest (a total at the end
  # doesn't), what is wrong with it, and whether that is in what it says of its grant.
  Row = Struct.new(:values, :vests, :error, :unclear)

  MAX_ROWS = 5_000

  HEADERS = {
    grant_identifier: %w[grant_id grant grant_identifier award_id award_number],
    ticker: %w[ticker symbol],
    grant_type: %w[grant_type award_type],
    grant_date: %w[grant_date award_date],
    total_units: %w[total_units granted_units units_granted grant_units],
    strike_price: %w[strike_price exercise_price strike],
    vest_date: %w[vest_date vesting_date release_date],
    units: %w[units quantity vest_units vested_units shares],
    units_withheld: %w[units_withheld withheld shares_withheld units_sold_for_taxes],
    net_proceeds: %w[net_proceeds proceeds net_cash]
  }.freeze
  DATES = %i[grant_date vest_date].freeze
  # What a grant is, set when it's added.
  IDENTITY = %i[ticker grant_type grant_date].freeze
  # What all of a grant's rows have to agree on.
  TERMS = (IDENTITY + %i[total_units strike_price]).freeze
  NUMBERS = %i[total_units strike_price units units_withheld net_proceeds].freeze

  # Unambiguous formats, tried after ISO dates and the family's own format.
  FALLBACK_DATE_FORMATS = [ "%b-%d-%Y", "%d-%b-%Y", "%b %d, %Y", "%d %b %Y" ].freeze

  # "1234", "12,5", ".5" and "0,125".
  PLAIN = /\A(?=.*\d)\d*[.,]?\d*\z/
  # "1,234.56", "1.234,56", "1,234,567" and "1.234.567".
  GROUPED_BY_THOUSANDS = /\A[1-9]\d{0,2}((,\d{3})+(\.\d*)?|(\.\d{3})+(,\d*)?)\z/
  # "1,234" and "1.234" are a thousand or a decimal, depending on who wrote it.
  READS_TWO_WAYS = /\A[1-9]\d{0,2}[.,]\d{3}\z/

  def initialize(account:, content:, default_ticker: nil)
    @account = account
    @content = content
    @default_ticker = default_ticker.to_s.strip.upcase.presence
  end

  def import!
    rows = parse_rows.map { |row| read(row) }
    report_contradictions(rows)
    imported = 0

    # Locked, so the same file sent twice updates what the first one added.
    account.with_lock do
      rows.each do |row|
        next if row.error || !row.vests

        # Its own transaction, so a grant isn't left behind by a vest that fails.
        EquityGrant.transaction(requires_new: true) { import_vest(row.values) }
        imported += 1
      rescue Error, ActiveRecord::RecordInvalid => e
        row.error = e
      end
    end

    errors = rows.each_with_index.filter_map { |row, index| t(:row_error, row: index + 2, message: message_of(row.error)) if row.error }
    Result.new(imported: imported, skipped: rows.size - imported - errors.size, errors: errors)
  end

  private
    attr_reader :account, :content, :default_ticker

    def t(key, **values)
      I18n.t(key, scope: "equity_grants.csv_import", **values)
    end

    def parse_rows
      # An upload arrives as bytes, and Excel starts its UTF-8 files with a mark.
      text = content.to_s.dup.force_encoding(Encoding::UTF_8)
      raise Error, t(:not_utf8) unless text.valid_encoding?

      csv = CSV.new(text.delete_prefix("\uFEFF"), headers: true, header_converters: ->(header) { normalize_header(header) })
      rows = csv.read
      raise Error, t(:too_many_rows, max: MAX_ROWS) if rows.size > MAX_ROWS
      raise Error, t(:columns_missing) unless %i[grant_identifier vest_date units].all? { |name| HEADERS[name].intersect?(rows.headers) }

      @columns = csv.headers.size
      rows
    rescue CSV::MalformedCSVError => e
      raise Error, t(:malformed, message: e.message)
    end

    def normalize_header(header)
      header.to_s.strip.downcase.gsub(/[^a-z0-9]+/, "_").delete_suffix("_")
    end

    def read(row)
      # The database refuses a NUL character, which would stop the whole import.
      return Row.new({}, true, Error.new(t(:invalid_text))) if row.fields.any? { |cell| cell.to_s.include?("\0") }
      # An unquoted "1,000" is two cells, and would be read as 1 unit.
      return Row.new({}, true, Error.new(t(:too_many_cells))) if row.size > @columns

      result = Row.new({})
      given = HEADERS.transform_values { |headers| row.filter_map { |header, cell| cell.to_s.strip.presence if headers.include?(header) }.uniq }
      given.each do |name, texts|
        read = texts.index_by { |text| read_cell(name, text) }
        # Two are enough to find the row's mistake, and the message has to stay short.
        raise Error, t(:columns_differ, values: read.values.first(2).map { |text| "\"#{text.truncate(40)}\"" }.to_sentence) if read.many?

        result.values[name] = read.keys.first if read.any?
      rescue Error => e
        result.error ||= e
        result.unclear ||= TERMS.include?(name)
      end

      result.vests = given[:vest_date].any? && given[:units].any? && !result.values[:units]&.zero?
      # What can't be read doesn't matter on a row with nothing vesting.
      result.error = result.unclear = nil unless result.vests
      result
    end

    def read_cell(name, text)
      check_currency(text) if name == :net_proceeds
      # A strike is in the currency the stock trades in, which isn't known until it
      # has a price, so a sign can't be checked.
      raise Error, t(:strike_with_sign, value: text.truncate(40)) if name == :strike_price && text.match?(/\p{Sc}/)
      return read_date(text) if DATES.include?(name)
      return read_number(text) if NUMBERS.include?(name)
      return read_grant_type(text) if name == :grant_type

      name == :ticker ? text.upcase : text
    end

    def read_grant_type(text)
      text.downcase.delete_suffix("s").presence_in(EquityGrant::GRANT_TYPES) or raise Error, t(:grant_type_unreadable, value: text.truncate(40))
    end

    # Which of two rows is right isn't known, so neither imports. Decided before
    # anything is saved, so the order of the rows and what could be saved don't matter.
    def report_contradictions(rows)
      @terms = rows.group_by { |row| row.values[:grant_identifier] }.except(nil).transform_values do |same_grant|
        terms = TERMS.index_with { |name| same_grant.filter_map { |row| row.values[name] }.uniq }
        report(same_grant, t(:rows_differ)) if same_grant.any?(&:unclear) || terms.values.any?(&:many?)

        same_grant.select(&:vests).group_by { |row| row.values[:vest_date] }.except(nil).each do |date, same_vest|
          report(same_vest, t(:vest_repeated, date: I18n.l(date, format: :long))) if same_vest.many?
        end
        terms.transform_values(&:first).compact
      end
    end

    def report(rows, message)
      rows.each { |row| row.error ||= Error.new(message) if row.vests }
    end

    def message_of(error)
      error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence : error.message
    end

    def import_vest(values)
      id = values[:grant_identifier] or raise Error, t(:grant_id_missing)
      grant = EquityGrant.where(account: account).find_or_initialize_by(grant_identifier: id)
      if grant.new_record?
        describe(grant)
      elsif values.slice(*IDENTITY).any? { |name, value| grant.public_send(name) != value }
        raise Error, t(:saved_grant_differs)
      end
      grant.update!(values.slice(:total_units, :strike_price))

      vest = grant.vests.find_or_initialize_by(vest_date: values[:vest_date])
      # It would never count or show, as in the Add vests form.
      raise Error, t(:after_forfeiture, date: I18n.l(grant.forfeited_on, format: :long)) if vest.new_record? && vest.forfeited?

      # The proceeds are in the account's currency now, which can have changed
      # since the vest was saved.
      vest.currency = account.currency if values[:net_proceeds]
      vest.update!(values.slice(:units, :units_withheld, :net_proceeds))
    end

    # From whichever of its rows give them. The ticker typed beside the file is only
    # for new grants, so it never replaces a saved one.
    def describe(grant)
      terms = @terms[grant.grant_identifier]
      identity = { ticker: default_ticker, **terms.slice(*IDENTITY) }
      raise Error, t(:ticker_missing) if identity[:ticker].nil?
      # Without a type it would be an RSU, worth the whole share price.
      raise Error, t(:strike_without_type) if terms[:strike_price]&.positive? && identity[:grant_type].nil?
      raise Error, t(:saved_without_id) if saved_without_id?(identity)

      grant.assign_attributes(identity)
    end

    # Whether the grant could be one saved without its ID, whose units would then
    # count twice. A type the file leaves out, or a date missing on either side,
    # could be the same.
    def saved_without_id?(identity)
      alike = EquityGrant.where(account: account, grant_identifier: nil, **identity.except(:grant_date))
      alike = alike.where(grant_date: [ identity[:grant_date], nil ]) if identity[:grant_date]
      alike.exists?
    end

    def read_date(text)
      formats = text.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? [ "%Y-%m-%d" ] : [ account.family.date_format, *FALLBACK_DATE_FORMATS ].compact
      # strptime ignores what follows the date, and _strptime names it.
      date = formats.lazy.filter_map { |format| Date.strptime(text, format) unless Date._strptime(text, format)&.key?(:leftover) rescue nil }.first
      # "%Y" reads the "26" of a two-digit year as the year 26.
      date if date && date.year.between?(1900, 9999) or raise Error, t(:date_unreadable, value: text.truncate(40))
    end

    # Proceeds are saved in the account's currency, so another's sign is reported.
    # One that no currency here uses, such as "￥", is let through, and several are
    # left to read_number, which can't read them.
    def check_currency(text)
      sign, *more = text.scan(/\p{Sc}/)
      currency = Money::Currency.new(account.currency)
      return if sign.nil? || more.any? || currency.symbol.include?(sign)
      return if Money::Currency.all_instances.none? { |other| other.symbol.include?(sign) }

      raise Error, t(:currency_differs, value: text.truncate(40), currency: currency.iso_code)
    end

    # Reads "$1,234.56", "1.234,56", "12,5", "(300.00)" and "-300". Anything
    # else, such as "1E+3", is reported: a digit left out would be a wrong number.
    def read_number(text)
      # One currency sign, before or after the number.
      digits = text.gsub(/\p{Space}/, "").sub(/(?<![\d.,])\p{Sc}|\p{Sc}(?![\d.,])/, "")
      negative = digits.match(/\A(?:-(.+)|\((.+)\))\z/)
      digits = negative.captures.compact.first if negative
      if digits.match?(READS_TWO_WAYS)
        ways = { whole: digits.delete(",."), decimal: "#{digits.tr(",", ".")}0" }
        raise Error, t(:number_reads_two_ways, value: text.truncate(40), **ways.transform_values { |way| "#{"-" if negative}#{way}" })
      end

      digits = digits.delete(digits[/[.,]/]) if digits.match?(GROUPED_BY_THOUSANDS)
      raise Error, t(:number_unreadable, value: text.truncate(40)) unless digits.match?(PLAIN)

      number = digits.tr(",", ".").to_d
      negative ? -number : number
    end
end
