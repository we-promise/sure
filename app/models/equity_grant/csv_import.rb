require "csv"

# Imports vests from a CSV, one row per vest. A row's grant ID says which grant
# it is about, and nothing else does: no grant is found by its ticker, type or date.
# Headers are matched loosely (case, spaces and common synonyms).
#
# Importing a file again updates the same vests: a value in the file replaces what
# is there, and an empty one leaves it. A saved grant's ticker, type and date are
# only changed on the grant itself, so a row that gives others is reported.
# A row that is reported changes nothing, and the other rows still import.
class EquityGrant::CsvImport
  # What the person can fix in the file, in their words.
  Error = Class.new(StandardError)
  Result = Data.define(:imported, :skipped, :errors)
  # What a row gives, by our names, what is wrong with it, and whether that is in
  # its ticker, type or date.
  Row = Struct.new(:values, :error, :unclear) do
    # False for a row with nothing vesting, such as a total at the end.
    def vests? = values[:vest_date].present? && values[:units].present? && !values[:units].zero?
  end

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
  end

  def import!
    rows = parse_rows.map { |row| read(row) }
    errors = rows.each_with_index.filter_map { |row, index| [ index, row.error.message ] if row.error }.to_h
    imported = 0

    # Locked, so the same file sent twice updates what the first one added.
    account.with_lock do
      @new_grants = new_grants(rows)
      @imported_vests = Set.new
      rows.each_with_index do |row, index|
        next if row.error || !row.vests?

        # Its own transaction, so a grant isn't left behind by a vest that fails.
        EquityGrant.transaction(requires_new: true) { import_vest(row.values) }
        imported += 1
      rescue Error, ActiveRecord::RecordInvalid => e
        errors[index] = message_of(e)
      end
    end

    Result.new(imported: imported, skipped: rows.size - imported - errors.size,
               errors: errors.sort.map { |index, message| t(:row_error, row: index + 2, message: message) })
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
      return Row.new({}, Error.new(t(:invalid_text))) if row.fields.any? { |cell| cell.to_s.include?("\0") }
      # An unquoted "1,000" is two cells, and would be read as 1 unit.
      return Row.new({}, Error.new(t(:too_many_cells))) if row.size > @columns

      result = Row.new({})
      HEADERS.each do |name, headers|
        text = headers.lazy.map { |header| row[header].to_s.strip }.find(&:present?)
        result.values[name] = read_cell(name, text) if text
        # The currency the stock trades in is the grant's to say.
        result.values[:strike_text] = text if name == :strike_price
      rescue Error => e
        result.error ||= e
        result.unclear ||= IDENTITY.include?(name)
      end
      read_grant_type(result)
      result
    end

    # One that can't be read doesn't matter on a row with nothing vesting.
    def read_grant_type(row)
      text = row.values.delete(:grant_type) or return
      type = text.downcase.delete_suffix("s").presence_in(EquityGrant::GRANT_TYPES)
      return row.values[:grant_type] = type if type
      return unless row.vests?

      row.error ||= Error.new(t(:grant_type_unreadable, value: text.truncate(40)))
      row.unclear = true
    end

    def read_cell(name, text)
      check_currency(text, Money::Currency.new(account.currency), :currency_differs) if name == :net_proceeds
      return read_date(text) if DATES.include?(name)
      return read_number(text) if NUMBERS.include?(name)

      name == :ticker ? text.upcase : text
    end

    # The ticker, type and date of each grant to add, by ID: what any of its rows
    # give, or nil if they don't agree or one can't be read. Decided before anything
    # is saved, so the order of the rows makes no difference.
    def new_grants(rows)
      by_id = rows.group_by { |row| row.values[:grant_identifier] }.except(nil)
      saved = EquityGrant.where(account: account, grant_identifier: by_id.keys).pluck(:grant_identifier)
      by_id.except(*saved).transform_values do |same_id|
        given = IDENTITY.index_with { |name| same_id.filter_map { |row| row.values[name] }.uniq }
        given.transform_values(&:first).compact unless same_id.any?(&:unclear) || given.values.any?(&:many?)
      end
    end

    def message_of(error)
      error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence : error.message
    end

    def import_vest(values)
      id = values[:grant_identifier] or raise Error, t(:grant_id_missing)
      grant = @new_grants.key?(id) ? new_grant(id) : saved_grant(id, values)
      check_currency(values[:strike_text], strike_currency(grant), :strike_currency_differs) if values[:strike_text]
      grant.update!(values.slice(:total_units, :strike_price))

      vest = grant.vests.find_or_initialize_by(vest_date: values[:vest_date])
      # It would never count or show, as in the Add vests form.
      raise Error, t(:after_forfeiture, date: I18n.l(grant.forfeited_on, format: :long)) if vest.new_record? && vest.forfeited?
      # A second row for the date would replace the first one's units.
      raise Error, t(:vest_repeated, date: I18n.l(vest.vest_date, format: :long)) if @imported_vests.include?(vest.id)

      # The proceeds are in the account's currency now, which can have changed
      # since the vest was saved.
      vest.currency = account.currency if values[:net_proceeds]
      vest.update!(values.slice(:units, :units_withheld, :net_proceeds))
      @imported_vests << vest.id
    end

    # Already saved when an earlier row added it. The ticker typed beside the file
    # is for new grants, so it never replaces a saved one.
    def new_grant(id)
      identity = @new_grants[id] or raise Error, t(:identity_differs)
      identity = { ticker: default_ticker, **identity }
      raise Error, t(:ticker_missing) if identity[:ticker].nil?
      raise Error, t(:saved_without_id) if saved_without_id?(identity)

      EquityGrant.where(account: account).find_or_initialize_by(grant_identifier: id).tap { |grant| grant.assign_attributes(identity) }
    end

    def saved_grant(id, values)
      grant = EquityGrant.find_by!(account: account, grant_identifier: id)
      raise Error, t(:saved_grant_differs) if values.slice(*IDENTITY).any? { |name, value| grant.public_send(name) != value }

      grant
    end

    # Whether the grant could be one saved without its ID, whose units would then
    # count twice. Of either type, when the file gives none.
    def saved_without_id?(identity)
      identity[:grant_date].present? && EquityGrant.exists?(account: account, grant_identifier: nil, **identity)
    end

    # The stock's own, once a price says it, and the account's until then.
    def strike_currency(grant)
      grant.latest_price&.currency || Money::Currency.new(account.currency)
    end

    def read_date(text)
      formats = text.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? [ "%Y-%m-%d" ] : [ account.family.date_format, *FALLBACK_DATE_FORMATS ].compact
      # strptime ignores what follows the date, and _strptime names it.
      date = formats.lazy.filter_map { |format| Date.strptime(text, format) unless Date._strptime(text, format)&.key?(:leftover) rescue nil }.first
      # "%Y" reads the "26" of a two-digit year as the year 26.
      date if date && date.year.between?(1900, 9999) or raise Error, t(:date_unreadable, value: text.truncate(40))
    end

    # Proceeds are saved in the account's currency and a strike in the one the
    # stock trades in, so another's sign is reported. One that no currency here
    # uses, such as "￥", is let through, and several are left to read_number,
    # which can't read them.
    def check_currency(text, currency, message)
      sign, *more = text.scan(/\p{Sc}/)
      return if sign.nil? || more.any? || currency.symbol.include?(sign)
      return if Money::Currency.all_instances.none? { |other| other.symbol.include?(sign) }

      raise Error, t(message, value: text.truncate(40), currency: currency.iso_code)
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
