require "csv"

# Imports vests from a CSV, one row per vest, grouping them into grants by
# grant ID, or by ticker, grant date and the type a row gives (a row needs an
# ID or a date).
# Headers are matched loosely (case, spaces and common synonyms).
#
# Importing a file again updates the same grants and vests: a value in the file
# replaces what is there, and an empty one leaves it. A row that can't be read
# is reported and changes nothing, and the other rows still import.
#
# Only rows that import say what the file gives: the ticker, type and date of a
# grant ID, whether it has types, and what it has on a day, which tells its grants
# apart. So when some fail, the import starts over without counting those. What
# they leave out for a grant ID is what its saved grant has.
class EquityGrant::CsvImport
  # What the person can fix in the file, in their words.
  Error = Class.new(StandardError)
  # A row that gives its grant ID something else than the rows before it.
  IdentityDiffers = Class.new(Error)
  Result = Data.define(:imported, :skipped, :errors)
  # What a row gives, by our names, and what is wrong with it.
  Row = Struct.new(:values, :error) do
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
  # What tells grants apart, besides their ID.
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
    vesting = rows.each_with_index.select { |row, index| row.vests? && !errors.key?(index) }

    # Locked, so the same file sent twice updates what the first one added.
    account.with_lock do
      counted = vesting
      saved = saved_identities(rows)
      loop do
        share_identities(rows, counted.map(&:first), saved)
        failed = import_rows(vesting, counted)
        break errors.merge!(failed.transform_values { |error| message_of(error) }) if counted.none? { |_, index| unusable?(failed[index]) }

        counted = counted.reject { |_, index| unusable?(failed[index]) }
      end
    end

    imported = vesting.count { |_, index| !errors.key?(index) }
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
      raise Error, t(:columns_missing) unless %i[vest_date units].all? { |name| HEADERS[name].intersect?(rows.headers) }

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
      end
      type = result.values[:grant_type]
      result.values[:grant_type] = type && grant_type_in(type)
      result.error ||= Error.new(t(:grant_type_unreadable, value: type.truncate(40))) if type && result.values[:grant_type].nil? && result.vests?
      result.values.compact!
      result
    end

    def read_cell(name, text)
      check_currency(text, Money::Currency.new(account.currency), :currency_differs) if name == :net_proceeds
      return read_date(text) if DATES.include?(name)
      return read_number(text) if NUMBERS.include?(name)

      name == :ticker ? text.upcase : text
    end

    # The rows of a grant ID are one grant, so one without a ticker, type or date
    # takes what another gives. What none gives is the saved grant's own. For a new
    # grant, a row that isn't imported can say it: there is nothing saved to replace,
    # and the date can show that the grant is already saved without its ID.
    def share_identities(rows, counted, saved)
      @identities = collect_identities(counted, {})
      @defaults = collect_identities(rows, @identities.dup).merge(saved)
    end

    # What the saved grants that the file names have, by ID.
    def saved_identities(rows)
      ids = rows.filter_map { |row| row.values[:grant_identifier] }.uniq
      EquityGrant.where(account: account, grant_identifier: ids).to_h do |grant|
        [ grant.grant_identifier, IDENTITY.index_with { |name| grant.public_send(name) }.compact ]
      end
    end

    # Adds what the rows give to the identities known by ID. One that gives an ID
    # something else than the rows before it adds nothing.
    def collect_identities(rows, known)
      rows.map(&:values).each do |values|
        next if values[:grant_identifier].nil? || identity_differs?(values, known)

        known[values[:grant_identifier]] = values.slice(*IDENTITY).merge(known.fetch(values[:grant_identifier], {}))
      end
      known
    end

    def identity_differs?(values, known)
      identity = known.fetch(values[:grant_identifier], {})
      values.slice(*IDENTITY).any? { |name, value| identity.fetch(name, value) != value }
    end

    def from_file(values) = @identities.fetch(values[:grant_identifier], {}).merge(values)

    # What the row's grant will have once it is imported.
    def with_identity(values) = @defaults.fetch(values[:grant_identifier], {}).merge(from_file(values))

    # Whether what the row says about the file no longer counts. One that differs
    # from its ID's other rows never did, and isn't a reason to start over.
    def unusable?(error) = error && !error.is_a?(IdentityDiffers)

    def message_of(error)
      error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.full_messages.to_sentence : error.message
    end

    # The errors of the rows that failed, by index. Nothing is saved if a counted
    # one is unusable, as another row could have been matched because of it.
    def import_rows(rows, counted)
      # A row that gives its ID something else is reported, so it isn't counted.
      values = counted.map { |row, _| row.values }.reject { |row| identity_differs?(row, @identities) }
      # An empty type means RSUs in a file that gives types.
      @types_given = values.any? { |row| row[:grant_type] }
      @ids_given = values.filter_map { |row| row[:grant_identifier] }.to_set
      @types_by_day = values.group_by { |row| with_identity(row).then { |full| [ ticker_of(full), full[:grant_date] ] } }
                            .transform_values { |same_day| { given: same_day.filter_map { |row| row[:grant_type] }.uniq, all: same_day.map { |row| type_of(with_identity(row)) }.uniq } }
      @types_by_day.default = { given: [], all: [] }
      @imported_vests = Set.new
      failed = {}

      EquityGrant.transaction(requires_new: true) do
        rows.each do |row, index|
          # Its own transaction, so a grant isn't left behind by a vest that fails.
          EquityGrant.transaction(requires_new: true) { import_vest(row.values) }
        rescue Error, ActiveRecord::RecordInvalid => e
          failed[index] = e
        end
        raise ActiveRecord::Rollback if counted.any? { |_, index| unusable?(failed[index]) }
      end
      failed
    end

    def import_vest(given)
      values = with_identity(given)
      grant = find_or_build_grant(values)
      grant.save!

      vest = grant.vests.find_or_initialize_by(vest_date: values[:vest_date])
      # It would never count or show, as in the Add vests form.
      raise Error, t(:after_forfeiture, date: I18n.l(grant.forfeited_on, format: :long)) if vest.new_record? && vest.forfeited?
      # A second row for the date would replace the first one's units.
      raise Error, t(:vest_repeated, date: I18n.l(vest.vest_date, format: :long)) if @imported_vests.include?(vest.id)

      # The proceeds are in the account's currency now, which can have changed
      # since the vest was saved.
      vest.currency = account.currency if values[:net_proceeds]
      vest.update!(values.slice(:units, :units_withheld, :net_proceeds))
      # Checked last, so a row that can't be saved either way is reported as such.
      raise IdentityDiffers, t(:identity_differs) if identity_differs?(given, @identities)

      @imported_vests << vest.id
      @identities[values[:grant_identifier]] = from_file(given).slice(*IDENTITY) if values[:grant_identifier]
    end

    # With the row's values, not saved yet. The ticker typed beside the file is
    # for new grants, so it can't replace one a grant already has.
    def find_or_build_grant(values)
      raise Error, t(:grant_key_missing) unless values[:grant_identifier] || values[:grant_date]

      grant = if values[:grant_identifier]
        EquityGrant.where(account: account).find_or_initialize_by(grant_identifier: values[:grant_identifier])
      else
        same_day_grant(values) || EquityGrant.new(account: account)
      end
      grant.assign_attributes(values.slice(*IDENTITY, :total_units, :strike_price))
      grant.ticker ||= default_ticker
      raise Error, t(:ticker_missing) if grant.ticker.blank?
      check_currency(values[:strike_text], strike_currency(grant), :strike_currency_differs) if values[:strike_text]

      # One of the two having an ID doesn't make them different grants, and a
      # second copy would count its units twice. Two that both have one are.
      identity_changed = grant.new_record? || IDENTITY.any? { |name| grant.attribute_changed?(name) }
      raise Error, t(:saved_without_id) if grant.grant_identifier && identity_changed && saved_alike(grant, values).any? { |saved| saved.grant_identifier.nil? }

      grant
    end

    # The stock's own, once a price says it, and the account's until then.
    def strike_currency(grant)
      (grant.latest_price unless grant.ticker_changed?)&.currency || Money::Currency.new(account.currency)
    end

    # The saved grant that a row without an ID is about, or nil for a new one.
    def same_day_grant(values)
      alike = saved_alike(EquityGrant.new(ticker: ticker_of(values), grant_date: values[:grant_date]), values)
      # One that the file names by its ID is another grant, if there is another.
      alike = alike.reject { |saved| @ids_given.include?(saved.grant_identifier) }.presence || alike
      raise Error, t(:several_grants_match) if alike.many?
      return unless (saved = alike.first)
      raise Error, t(:saved_with_id, id: saved.grant_identifier) if saved.grant_identifier
      raise Error, t(:grant_type_differs) if type_of(values) && saved.grant_type != type_of(values)

      saved
    end

    # The saved grants of the grant's ticker and date that the row could be about:
    # those of its type or, without any, those of a type the file doesn't give
    # that day. All of them when the row's type is a guess.
    def saved_alike(grant, values)
      return [] unless grant.grant_date

      saved = EquityGrant.where(account: account, ticker: grant.ticker, grant_date: grant.grant_date).where.not(id: grant.id).to_a
      types = @types_by_day[[ grant.ticker, grant.grant_date ]]
      return saved unless values[:grant_type] || types[:given].any?

      saved.select { |other| other.grant_type == type_of(values) }.presence || saved.reject { |other| types[:all].include?(other.grant_type) }
    end

    def ticker_of(values) = values[:ticker] || default_ticker

    # RSUs and options granted on one day are told apart by type. An empty type
    # means RSUs in a file that gives types, and any grant in one that doesn't.
    def type_of(values) = values[:grant_type] || ("rsu" if @types_given)

    def grant_type_in(text) = text.downcase.delete_suffix("s").presence_in(EquityGrant::GRANT_TYPES)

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
