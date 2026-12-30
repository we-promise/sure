require "csv"

# Imports vests from a CSV, one row per vest, grouping them into grants by
# grant ID, or by ticker, grant date and the type a row gives (a row needs an
# ID or a date).
# Headers are matched loosely (case, spaces and common synonyms).
#
# Importing a file again updates the same grants and vests: a value in the file
# replaces what is there, and an empty one leaves it. A row that can't be read
# is reported and changes nothing, and the other rows still import.
class EquityGrant::CsvImport
  # What the person can fix in the file, in their words.
  Error = Class.new(StandardError)
  Result = Data.define(:imported, :skipped, :errors)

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
  NUMBERS = %i[total_units strike_price units units_withheld net_proceeds].freeze

  # Unambiguous formats, tried after ISO dates and the family's own format.
  FALLBACK_DATE_FORMATS = [ "%b-%d-%Y", "%d-%b-%Y", "%b %d, %Y", "%d %b %Y" ].freeze

  # "1,234", "1,234,567" and "1.234.567". A lone "1.234" is a decimal, and so
  # is "0,125".
  GROUPED_BY_THOUSANDS = /\A[1-9]\d{0,2}((,\d{3})+|(\.\d{3}){2,})\z/

  def initialize(account:, content:, default_ticker: nil)
    @account = account
    @content = content
    @default_ticker = default_ticker.to_s.strip.upcase.presence
    @imported_vests = Set.new
  end

  def import!
    rows = parse_rows
    # A type that can't be read says nothing about the rows without one.
    @types_given = rows.any? { |row| HEADERS[:grant_type].any? { |header| grant_type_in(row[header].to_s.strip) } }
    readings = rows.map do |row|
      read(row)
    rescue Error => e
      e
    end
    vesting = readings.grep(Hash).select { |values| vests?(values) }
    @types_imported = vesting.any? { |values| values[:grant_type] }
    @types_by_day = vesting.group_by { |values| day_of(values) }.transform_values { |same_day| same_day.map { |values| type_of(values) } }
    @tickers_by_identifier = vesting.select { |values| values[:ticker] && values[:grant_identifier] }.reverse.to_h { |values| [ values[:grant_identifier], values[:ticker].upcase ] }
    # Whatever the ID, unlike @types_by_day.
    @types_on_date = vesting.each_with_object(Hash.new { |types, day| types[day] = Set.new }) do |values, types|
      ticker = values[:ticker]&.upcase || @tickers_by_identifier[values[:grant_identifier]] || default_ticker
      types[[ ticker, values[:grant_date] ]] << type_of(values)
    end
    imported = 0
    errors = []

    # Locked, so the same file sent twice updates what the first one added.
    account.with_lock do
      readings.each_with_index do |values, index|
        raise values if values.is_a?(Error)

        # Its own transaction, so a grant isn't left behind by a vest that fails.
        EquityGrant.transaction(requires_new: true) { imported += 1 if import_vest(values) }
      rescue Error, ActiveRecord::RecordInvalid => e
        errors << t(:row_error, row: index + 2, message: e.message)
      end
    end

    Result.new(imported: imported, skipped: rows.size - imported - errors.size, errors: errors)
  end

  private
    attr_reader :account, :content, :default_ticker, :imported_vests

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
      raise Error, t(:columns_missing) unless %i[vest_date units].all? { |name| HEADERS[name].intersect?(rows.headers) }

      @columns = csv.headers.size
      rows
    rescue CSV::MalformedCSVError => e
      raise Error, t(:malformed, message: e.message)
    end

    def normalize_header(header)
      header.to_s.strip.downcase.gsub(/[^a-z0-9]+/, "_").delete_suffix("_")
    end

    # The row's values by our names, dates and numbers read, without the empty ones.
    def read(row)
      # The database refuses a NUL character, which would stop the whole import.
      raise Error, t(:invalid_text) if row.fields.any? { |cell| cell.to_s.include?("\0") }
      # An unquoted "1,000" is two cells, and would be read as 1 unit.
      raise Error, t(:too_many_cells) if row.size > @columns

      values = HEADERS.filter_map do |name, headers|
        text = headers.lazy.map { |header| row[header].to_s.strip }.find(&:present?)
        next unless text

        check_currency(text) if name == :net_proceeds
        [ name, DATES.include?(name) ? read_date(text) : NUMBERS.include?(name) ? read_number(text) : text ]
      end.to_h
      values[:grant_type] = read_grant_type(values[:grant_type]) if values[:grant_type] && vests?(values)
      check_usable(values) if vests?(values)
      values
    end

    # Reported before any row is saved, so a row that can't be saved doesn't
    # count when the others are matched to their grants.
    def check_usable(values)
      grant = EquityGrant.new(account: account, **values.slice(:ticker, :total_units, :strike_price))
      vest = EquityVest.new(values.slice(:vest_date, :units, :units_withheld, :net_proceeds))
      messages = [ grant, vest ].flat_map do |record|
        record.validate
        record.errors.select { |error| values.key?(error.attribute) }.map(&:full_message)
      end
      raise Error, messages.to_sentence if messages.any?
    end

    # False for a row with nothing vesting, such as a total at the end.
    def vests?(values) = values[:vest_date].present? && values[:units].present? && !values[:units].zero?

    def import_vest(values)
      return false unless vests?(values)

      grant = find_or_build_grant(values)
      grant.assign_attributes(values.slice(:ticker, :grant_date, :total_units, :strike_price, :grant_type))
      grant.save!

      vest = grant.vests.find_or_initialize_by(vest_date: values[:vest_date])
      # It would never count or show, as in the Add vests form.
      raise Error, t(:after_forfeiture, date: I18n.l(grant.forfeited_on, format: :long)) if vest.new_record? && vest.forfeited?
      # A second row for the date would replace the first one's units.
      raise Error, t(:vest_repeated, date: I18n.l(vest.vest_date, format: :long)) if imported_vests.include?(vest.id)

      # The proceeds are in the account's currency now, which can have changed
      # since the vest was saved.
      vest.currency = account.currency if values[:net_proceeds]
      vest.update!(values.slice(:units, :units_withheld, :net_proceeds))
      imported_vests << vest.id
    end

    # The ticker typed beside the file is for new grants, so it can't replace
    # one a grant already has. A row without a ticker takes the one another row
    # gives its grant ID, so importing again reads the same rows.
    def find_or_build_grant(values)
      grant = if values[:grant_identifier]
        account.equity_grants.find_or_initialize_by(grant_identifier: values[:grant_identifier]).tap do |found|
          found.ticker ||= values[:ticker] || @tickers_by_identifier[values[:grant_identifier]]
        end
      elsif values[:grant_date]
        find_or_build_same_day_grant(values)
      else
        raise Error, t(:grant_key_missing)
      end

      grant.ticker ||= ticker_of(values)
      raise Error, t(:ticker_missing) if grant.ticker.blank?
      # A grant given its date later can turn out to be one saved by date.
      check_not_saved_already(grant, values) if grant.new_record? || grant.grant_date != values[:grant_date]
      grant
    end

    # One of the two having an ID doesn't make them different grants, and a
    # second copy would count its units twice. Two that both have one are. As for
    # rows without IDs, one saved as a type the file doesn't give could be this one.
    def check_not_saved_already(grant, values)
      return unless values[:grant_date]

      day = [ grant.ticker.upcase, values[:grant_date] ]
      other_types = @types_on_date[day].to_a.compact - [ type_of(values) ]
      alike = account.equity_grants.where(ticker: day.first, grant_date: day.last).where.not(grant_type: other_types)
      if grant.grant_identifier
        raise Error, t(:saved_without_id) if alike.exists?(grant_identifier: nil)
      elsif (saved_id = alike.where.not(grant_identifier: nil).pick(:grant_identifier))
        raise Error, t(:saved_with_id, id: saved_id)
      end
    end

    # RSUs and options granted on one day are told apart by type. An empty type
    # means RSUs in a file that gives types, and any grant in one that doesn't.
    def find_or_build_same_day_grant(values)
      new_grant = { ticker: ticker_of(values), grant_date: values[:grant_date], grant_type: type_of(values) }.compact
      same_day = account.equity_grants.where(grant_identifier: nil, ticker: ticker_of(values), grant_date: values[:grant_date])
      matches = same_day.where(new_grant.slice(:grant_type)).to_a
      # When only rows that aren't imported give types, "RSUs" is a guess.
      alike = values[:grant_type] || @types_imported ? matches : same_day
      raise Error, t(:several_grants_match) if alike.many?

      # One saved as a type the file doesn't give that day could be this grant
      # or a second one.
      raise Error, t(:grant_type_differs) if matches.empty? && same_day.where.not(grant_type: @types_by_day[day_of(values)]).exists?

      matches.first || account.equity_grants.new(new_grant)
    end

    def ticker_of(values) = values[:ticker]&.upcase || default_ticker

    def type_of(values) = values[:grant_type] || ("rsu" if @types_given)

    # What tells grants without an ID apart, besides their type.
    def day_of(values) = [ ticker_of(values), values[:grant_date], values[:grant_identifier] ]

    def read_grant_type(text)
      grant_type_in(text) || raise(Error, t(:grant_type_unreadable, value: text.truncate(40)))
    end

    def grant_type_in(text) = text.downcase.delete_suffix("s").presence_in(EquityGrant::GRANT_TYPES)

    def read_date(text)
      formats = text.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? [ "%Y-%m-%d" ] : [ account.family.date_format, *FALLBACK_DATE_FORMATS ].compact
      # strptime ignores what follows the date, and _strptime names it.
      date = formats.lazy.filter_map { |format| Date.strptime(text, format) unless Date._strptime(text, format)&.key?(:leftover) rescue nil }.first
      # "%Y" reads the "26" of a two-digit year as the year 26.
      date if date && date.year.between?(1900, 9999) or raise Error, t(:date_unreadable, value: text.truncate(40))
    end

    # Proceeds are saved in the account's currency, so another's sign is
    # reported. One that no currency here uses, such as "￥", is let through, and
    # several are left to read_number, which can't read them.
    def check_currency(text)
      currency = Money::Currency.new(account.currency)
      sign, *more = text.scan(/\p{Sc}/)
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

      number = plain_number(digits) or raise Error, t(:number_unreadable, value: text.truncate(40))
      negative ? -number : number
    end

    # The last "," or "." is the decimal separator, unless it groups thousands.
    def plain_number(digits)
      return BigDecimal(digits.delete(",.")) if digits.match?(GROUPED_BY_THOUSANDS)

      whole, separator, fraction = digits.rpartition(/[,.]/)
      whole, fraction = fraction, "" if separator.empty?
      return unless "#{whole}#{fraction}".match?(/\d/) && fraction.match?(/\A\d*\z/)
      return if whole.include?(separator) && separator.present?
      return unless whole.match?(/\A\d*\z/) || whole.match?(GROUPED_BY_THOUSANDS) || whole.match?(/\A[1-9]\d{0,2}\.\d{3}\z/)

      BigDecimal("#{whole.delete(",.").presence || 0}.#{fraction.presence || 0}")
    end
end
