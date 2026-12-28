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

  # "1,234", "1,234,567" and "1.234.567". A lone "1.234" is a decimal.
  GROUPED_BY_THOUSANDS = /\A\d{1,3}((,\d{3})+|(\.\d{3}){2,})\z/

  def initialize(account:, content:, default_ticker: nil)
    @account = account
    @content = content
    @default_ticker = default_ticker.to_s.strip.upcase.presence
    @imported_vests = Set.new
    @imported_grants = Set.new
  end

  def import!
    rows = parse_rows
    @types_given = rows.any? { |row| HEADERS[:grant_type].any? { |header| row[header].present? } }
    imported = 0
    errors = []

    # Locked, so the same file sent twice updates what the first one added.
    account.with_lock do
      rows.each_with_index do |row, index|
        # Its own transaction, so a grant isn't left behind by a vest that fails.
        EquityGrant.transaction(requires_new: true) { imported += 1 if import_vest(read(row)) }
      rescue Error, ActiveRecord::RecordInvalid => e
        errors << t(:row_error, row: index + 2, message: e.message)
      end
    end

    Result.new(imported: imported, skipped: rows.size - imported - errors.size, errors: errors)
  end

  private
    attr_reader :account, :content, :default_ticker, :imported_vests, :imported_grants

    def t(key, **values)
      I18n.t(key, scope: "equity_grants.csv_import", **values)
    end

    def parse_rows
      # An upload arrives as bytes, and Excel starts its UTF-8 files with a mark.
      text = content.to_s.dup.force_encoding(Encoding::UTF_8)
      raise Error, t(:not_utf8) unless text.valid_encoding?

      rows = CSV.parse(text.delete_prefix("\uFEFF"), headers: true, header_converters: ->(header) { normalize_header(header) })
      raise Error, t(:too_many_rows, max: MAX_ROWS) if rows.size > MAX_ROWS
      raise Error, t(:columns_missing) unless %i[vest_date units].all? { |name| HEADERS[name].intersect?(rows.headers) }

      rows
    rescue CSV::MalformedCSVError => e
      raise Error, t(:malformed, message: e.message)
    end

    def normalize_header(header)
      header.to_s.strip.downcase.gsub(/[^a-z0-9]+/, "_").delete_suffix("_")
    end

    # The row's values by our names, dates and numbers read, without the empty ones.
    def read(row)
      HEADERS.filter_map do |name, headers|
        text = headers.lazy.map { |header| row[header].to_s.strip }.find(&:present?)
        next unless text

        [ name, DATES.include?(name) ? read_date(text) : NUMBERS.include?(name) ? read_number(text) : text ]
      end.to_h
    end

    # False for a row with nothing vesting, such as a total at the end.
    def import_vest(values)
      return false if values[:vest_date].nil? || values[:units].nil? || values[:units].zero?

      values[:grant_type] = read_grant_type(values[:grant_type]) if values[:grant_type]
      grant = find_or_build_grant(values)
      grant.assign_attributes(values.slice(:ticker, :grant_date, :total_units, :strike_price, :grant_type))
      grant.save!

      vest = grant.vests.find_or_initialize_by(vest_date: values[:vest_date])
      # A second row for the date would replace the first one's units.
      raise Error, t(:vest_repeated, date: I18n.l(vest.vest_date, format: :long)) if imported_vests.include?(vest.id)

      vest.update!(values.slice(:units, :units_withheld, :net_proceeds))
      imported_vests << vest.id
      imported_grants << grant.id
    end

    # The ticker typed beside the file is for new grants, so it can't replace
    # one a grant already has.
    def find_or_build_grant(values)
      ticker = values[:ticker]&.upcase || default_ticker
      grant = if values[:grant_identifier]
        account.equity_grants.find_or_initialize_by(grant_identifier: values[:grant_identifier])
      elsif values[:grant_date]
        find_or_build_same_day_grant(ticker, values)
      else
        raise Error, t(:grant_key_missing)
      end

      grant.ticker ||= ticker
      raise Error, t(:ticker_missing) if grant.ticker.blank?
      grant
    end

    # RSUs and options granted on one day are told apart by type. An empty type
    # means RSUs in a file that gives types, and any grant in one that doesn't.
    def find_or_build_same_day_grant(ticker, values)
      type = values[:grant_type] || ("rsu" if @types_given)
      same_day = account.equity_grants.where(grant_identifier: nil, ticker: ticker, grant_date: values[:grant_date])
      grant = same_day.where({ grant_type: type }.compact).order(grant_type: :desc).first
      # One saved earlier as the other type could be this grant or a second one.
      raise Error, t(:grant_type_differs) if grant.nil? && same_day.where.not(id: imported_grants.to_a).exists?

      grant || account.equity_grants.new({ ticker: ticker, grant_date: values[:grant_date], grant_type: type }.compact)
    end

    def read_grant_type(text)
      text.downcase.delete_suffix("s").presence_in(EquityGrant::GRANT_TYPES) || raise(Error, t(:grant_type_unreadable, value: text.truncate(40)))
    end

    def read_date(text)
      formats = text.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? [ "%Y-%m-%d" ] : [ account.family.date_format, *FALLBACK_DATE_FORMATS ].compact
      date = formats.lazy.filter_map { |format| Date.strptime(text, format) rescue nil }.first
      # "%Y" reads the "26" of a two-digit year as the year 26.
      date if date && date.year >= 1900 or raise Error, t(:date_unreadable, value: text.truncate(40))
    end

    # Reads "$1,234.56", "1.234,56", "12,5", "(300.00)" and "-300". Anything
    # else, such as "1E+3", is reported: a digit left out would be a wrong number.
    def read_number(text)
      digits = text.gsub(/[\p{Space}\p{Sc}]/, "")
      negative = digits.match?(/\A(-.+|\(.+\))\z/)
      digits = digits.delete("-()") if negative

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
      return unless whole.match?(/\A\d*\z/) || whole.match?(GROUPED_BY_THOUSANDS) || whole.match?(/\A\d{1,3}\.\d{3}\z/)

      BigDecimal("#{whole.delete(",.").presence || 0}.#{fraction.presence || 0}")
    end
end
