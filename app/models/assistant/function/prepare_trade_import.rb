# frozen_string_literal: true

# Prepares a broker trade CSV for import the way the manual import screens do,
# and stops before anything is imported.
#
# The steps are the manual flow's own: create the TradeImport as
# ImportsController#create does, store the CSV as Import::UploadsController
# does, set the column labels as Import::ConfigurationsController does, then
# generate_rows_from_csv and sync_mappings. So the rows this produces are the
# rows the manual mapping produces for the same choices -- the tool only picks
# the column labels. No entry, trade or security is written: the import stays
# pending until it is published.
class Assistant::Function::PrepareTradeImport < Assistant::Function
  # replace_import_id deletes the earlier pending import.
  annotate :destructive

  # Header spellings brokers use, per column key. Matched case- and
  # punctuation-insensitively; an explicit column_mapping always wins.
  HEADER_SYNONYMS = {
    "date" => [ "date", "trade date", "transaction date", "execution date" ],
    "ticker" => [ "ticker", "symbol", "ticker symbol", "security symbol", "instrument" ],
    "qty" => [ "qty", "quantity", "shares", "units", "no of shares" ],
    "price" => [ "price", "unit price", "share price", "price per share", "execution price" ],
    "currency" => [ "currency", "ccy", "trade currency" ],
    "exchange_operating_mic" => [ "exchange operating mic", "mic", "exchange mic" ],
    "name" => [ "name", "description", "security name" ],
    "account" => [ "account", "account name" ]
  }.freeze
  # A time of day after a date ("10:30", "T10:30:00Z", " 3:05 PM"), which the
  # rows ignore. Digits that are not a time (the "26" left when %y reads only
  # "20" of 2026) are not this.
  TRAILING_TIME = /\A(?:\s+|T)\d{1,2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:\s*(?:[AaPp][Mm]|Z|[+-]\d{2}:?\d{2}))?\s*\z/
  MAX_INVALID_ROWS_REPORTED = 20
  SAMPLE_ROWS = 5

  class << self
    def name
      "prepare_trade_import"
    end

    def description
      <<~INSTRUCTIONS
        Prepares a CSV of investment trades (buys and sells) from a broker for import,
        and stops before anything is imported. Pass the CSV text as csv_content,
        exactly as the user gave it: do not retype, reorder or drop any line.

        It works out which column holds the date, ticker, quantity, price and, when
        present, currency, exchange MIC, name and account, detects the date format,
        and checks every row. The result lists the mapping it chose, the rows that
        will not import and why, and a sample of the parsed rows. Nothing is written
        to the user's accounts: the import is left pending for the user to review.

        When date_format_ambiguous is true, every date in the file reads under more
        than one format (for example 05/03/2026 as 5 March or 3 May). Ask the user
        which is right before they publish, and call again with that date_format if
        it is one of date_format_alternatives. Ask the user to check rows_count
        against the number of trades in their file.

        When you call again to correct a date_format or a column for the same file, pass
        replace_import_id with the import_id the earlier call returned, so that pending
        import is replaced instead of left beside the corrected one.

        Pass column_mapping to correct a column the detection got wrong, using the
        CSV's own header names. Positive quantities are buys and negative are sells
        unless signage_convention says otherwise. Ask which account to import into
        when the CSV has no account column.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "csv_content" ],
      properties: {
        csv_content: { type: "string", description: "The CSV file's text, header row first" },
        account_id: { type: "string", description: "Account UUID (from get_accounts) to import every row into. Leave out when the CSV has an account column." },
        replace_import_id: { type: "string", description: "import_id from an earlier call for the same file. That pending import is replaced by this one." },
        column_mapping: {
          type: "object",
          description: "Header name to use for a column, overriding detection",
          properties: Assistant::Function::PrepareTradeImport::HEADER_SYNONYMS.keys.index_with { { type: "string" } }
        },
        date_format: { type: "string", description: "strptime format of the date column, e.g. %d/%m/%Y. Detected when left out." },
        number_format: { type: "string", enum: Import::NUMBER_FORMATS.keys, description: "How numbers are written. Defaults to 1,234.56, as the manual import does." },
        signage_convention: { type: "string", enum: Import::SIGNAGE_CONVENTIONS, description: "inflows_positive (default): a positive quantity is a buy" },
        col_sep: { type: "string", enum: Import::SEPARATORS.map(&:last), description: "Column separator. Detected when left out." }
      }
    )
  end

  def call(params = {})
    csv_content = params["csv_content"].to_s
    return error("csv_required", "Pass the CSV text as csv_content.") if csv_content.blank?
    return error("csv_too_large", "The CSV is larger than #{Import.max_csv_size / 1.megabyte} MB.") if csv_content.bytesize > Import.max_csv_size

    account = nil
    if params["account_id"].present?
      return error("invalid_account_id", "account_id must be a UUID from get_accounts.") unless valid_uuid?(params["account_id"])

      account = user.accessible_accounts.find_by(id: params["account_id"])
      return error("account_not_found", "No account with that id is available to this user.") unless account
    end

    replaced = nil
    if params["replace_import_id"].present?
      return error("invalid_import_id", "replace_import_id must be an import_id from an earlier call.") unless valid_uuid?(params["replace_import_id"])

      replaced = family.imports.where(type: "TradeImport", status: "pending").find_by(id: params["replace_import_id"])
      return import_not_found unless replaced&.accounts_writable_by?(user)
    end

    col_sep = params["col_sep"].presence || detect_col_sep(csv_content)
    parsed = Import.parse_csv_str(csv_content, col_sep: col_sep)
    headers = Array(parsed.headers).compact
    return error("csv_invalid", "The CSV needs a header row and at least one row of data.") if headers.empty? || parsed.empty?

    mapping = column_mapping(headers, params["column_mapping"], account)
    return mapping if mapping.key?(:error)

    # One transaction, so a refusal raised while the rows are generated (the
    # import's own header check, for one) leaves no pending import behind.
    date_format = params["date_format"].presence || detect_date_format(parsed, mapping["date"])
    date_format_alternatives = params["date_format"].present? ? [] : other_readings(parsed, mapping["date"], date_format)

    import = Import.transaction do
      if replaced
        # Under the row lock publish_later claims with, so an import claimed
        # since it was read above is left alone. Raised, not returned: a
        # return inside a transaction commits it.
        replaced.lock!
        raise ActiveRecord::RecordNotFound unless replaced.pending?

        replaced.destroy!
      end
      family.imports.create!(
        type: "TradeImport",
        account: account,
        date_format: date_format,
        number_format: params["number_format"].presence,
        signage_convention: params["signage_convention"].presence || "inflows_positive",
        col_sep: col_sep,
        raw_file_str: csv_content,
        **mapping.transform_keys { |key| :"#{key}_col_label" }
      ).tap do |created|
        created.generate_rows_from_csv
        created.reload.sync_mappings(user: user)
      end
    end

    summary(import, mapping, headers, date_format_alternatives)
  rescue ActiveRecord::RecordNotFound
    import_not_found
  rescue ActiveRecord::RecordInvalid => e
    error("import_invalid", e.record.errors.full_messages.to_sentence)
  rescue CSV::MalformedCSVError => e
    error("csv_invalid", "The CSV could not be read: #{e.message}")
  end

  private
    # { "date" => "Trade Date", ... } for every key with a column, or an error
    # naming what is missing. Explicit choices must be real headers.
    def column_mapping(headers, explicit, account)
      explicit = (explicit || {}).to_h.transform_keys(&:to_s).compact_blank
      unknown_keys = explicit.keys - HEADER_SYNONYMS.keys
      return error("invalid_column_mapping", "Unknown column keys: #{unknown_keys.join(", ")}.") if unknown_keys.any?

      not_headers = explicit.values - headers
      return error("invalid_column_mapping", "These are not headers in the CSV: #{not_headers.join(", ")}.", headers: headers) if not_headers.any?

      keys = HEADER_SYNONYMS.keys
      keys -= [ "account" ] if account
      by_normal = headers.index_by { |header| normalize(header) }

      mapping = keys.each_with_object({}) do |key, chosen|
        header = explicit[key] || HEADER_SYNONYMS[key].lazy.map { |synonym| by_normal[synonym] }.find(&:present?)
        chosen[key] = header if header
      end

      required = TradeImport.new(account: account).required_column_keys.map(&:to_s)
      missing = required - mapping.keys
      if missing.any?
        return error(
          "columns_not_found",
          "No column was found for: #{missing.join(", ")}. Pass column_mapping with the header names to use.",
          headers: headers, detected: mapping
        )
      end

      mapping
    end

    def summary(import, mapping, headers, date_format_alternatives)
      rows = import.rows.ordered.to_a
      invalid = rows.reject(&:valid?)

      {
        import_id: import.id,
        status: "pending",
        account: import.account && { id: import.account.id, name: import.account.name },
        column_mapping: mapping,
        unmapped_headers: headers - mapping.values,
        date_format: import.date_format,
        date_format_ambiguous: date_format_alternatives.any?,
        date_format_alternatives: date_format_alternatives,
        number_format: import.number_format,
        signage_convention: import.signage_convention,
        rows_count: rows.size,
        valid_rows_count: rows.size - invalid.size,
        invalid_rows: invalid.first(MAX_INVALID_ROWS_REPORTED).map do |row|
          { row_number: row.source_row_number, errors: row.errors.full_messages }
        end,
        accounts_to_create: import.account ? 0 : Import::AccountMapping.for_import(import).creational.count,
        tickers: rows.map(&:ticker).compact_blank.uniq.sort,
        sample_rows: rows.first(SAMPLE_ROWS).map do |row|
          { row_number: row.source_row_number, date: row.date, ticker: row.ticker, qty: row.qty, price: row.price, currency: row.currency, account: row.account.presence }.compact
        end,
        note: "Nothing has been imported. The import is pending; it can be reviewed and published from the imports page."
      }
    end

    def normalize(header)
      header.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish
    end

    def detect_col_sep(csv_content)
      first_line = csv_content.lines.first.to_s
      first_line.count(";") > first_line.count(",") ? ";" : ","
    end

    def detect_date_format(parsed, date_header)
      samples = date_samples(parsed, date_header)
      Import.detect_date_format(samples, candidates: whole_reading_candidates(samples), fallback: family.date_format, limit: nil)
    end

    # Import.detect_date_format counts a partial parse as a reading, so a
    # format that reads some date only in part (13/01/2025 under %d/%m/%y is
    # 13 January 2020) could outscore the right one. It is not a candidate
    # when another format reads that date whole. A time after the date does
    # not make a reading partial, as read_all ignores it too.
    def whole_reading_candidates(samples)
      candidates = date_format_candidates
      distinct_dates(samples).each do |sample|
        partial = candidates.select { |format| Date._strptime(sample, format)&.key?(:leftover) && !read_all([ sample ], format) }
        candidates -= partial if candidates.any? { |format| read_all([ sample ], format) }
      end
      candidates
    end

    # The other formats that read every sample date, as different dates from
    # the chosen format (so %e/%m/%Y beside %d/%m/%Y is not an alternative).
    # Import.detect_date_format breaks a tie by candidate order, which is
    # a guess when, say, every day in the file is 12 or under.
    #
    # A date the chosen format cannot read is reported as an invalid row, and
    # is left out here so it does not hide that the rest read two ways.
    def other_readings(parsed, date_header, chosen)
      samples = distinct_dates(date_samples(parsed, date_header)).select { |sample| read_all([ sample ], chosen) }
      return [] if samples.empty?

      chosen_dates = read_all(samples, chosen)

      date_format_candidates.each_with_object({}) do |format, by_dates|
        dates = read_all(samples, format)
        by_dates[dates] ||= format if dates && dates != chosen_dates
      end.values
    end

    # Date.strptime accepts trailing text (05/03/2026 under %d/%m/%y is
    # 5 March 2020), so a reading must use the whole sample -- except a time
    # of day after the date, which Import::Row ignores too. Without that,
    # 05/03/2026 10:30:00 read under no format, and a file of such dates
    # never reported that it reads both day first and month first.
    def read_all(samples, format)
      samples.map do |sample|
        parts = Date._strptime(sample, format)
        return nil if parts.nil?
        return nil if parts.key?(:leftover) && !parts[:leftover].match?(TRAILING_TIME)

        Date.strptime(sample, format)
      end
    rescue Date::Error, ArgumentError
      nil
    end

    # Every row's date: a date the first rows leave ambiguous can be settled
    # by a later one, and the chosen format must read every row.
    def date_samples(parsed, date_header)
      parsed.map { |row| row[date_header] }
    end

    def distinct_dates(samples)
      samples.map { |sample| sample.to_s.strip }.compact_blank.uniq
    end

    def date_format_candidates
      Family::DATE_FORMATS.map(&:last) + Import::CSV_ONLY_DATE_FORMATS.map(&:last)
    end

    def import_not_found
      error("import_not_found", "No pending trade import with that id is available to replace.")
    end

    def error(key, message, **details)
      { error: key, message: message, **details }
    end
end
