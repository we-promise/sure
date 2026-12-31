# Parses QIF (Quicken Interchange Format) files.
#
# A QIF file is a plain-text format exported by Quicken. It is divided into
# sections, each introduced by a "!Type:<name>" header line.  Records within
# a section are terminated by a "^" line.  Each data line starts with a single
# letter field code followed immediately by the value.
#
# Sections handled:
#   !Type:Tag      – tag definitions (N=name, D=description)
#   !Type:Cat      – category definitions (N=name, D=description, I=income, E=expense)
#   !Type:Security – security definitions (N=name, S=ticker, T=type)
#   !Type:CCard / !Type:Bank / !Type:Cash / !Type:Oth L  – transactions
#   !Type:Invst    – investment transactions
#
# Account sections with a type outside TRANSACTION_TYPES (e.g. "Oth T" from
# Lexware FinanzManager) are read like "Bank" sections; see
# unknown_account_types.
#
# An optional "!Option:MDY" or "!Option:DMY" line declares whether numeric
# dates put the month or the day first.
#
# Transaction field codes:
#   D  date        M/ D'YY  or  MM/DD'YYYY
#   T  amount      may include commas, e.g. "-1,234.56"
#   U  amount      same as T (alternate field)
#   P  payee
#   M  memo
#   L  category    plain name or [TransferAccount]; /Tag suffix is supported
#   N  check/ref   (not a tag – the check number or reference)
#   C  cleared     X = cleared, * = reconciled
#   ^  end of record
#
# Investment-specific field codes (in !Type:Invst records):
#   N  action      Buy, Sell, Div, XIn, XOut, IntInc, CGLong, CGShort, etc.
#   Y  security    security name (matches N field in !Type:Security)
#   I  price       price per share
#   Q  quantity    number of shares
#   T  total       total cash amount of transaction
#   L  category    or the [Account] cash moved to or from, or "Category|[Account]"
#   $  transfer    cash moved to or from that account
module QifParser
  TRANSACTION_TYPES = %w[CCard Bank Cash Invst Oth\ L Oth\ A].freeze
  GENERIC_TRANSACTION_TYPES = TRANSACTION_TYPES - [ "Invst" ]

  # Payees that mark an account's starting balance. Quicken writes
  # "Opening Balance"; German exports (e.g. Lexware FinanzManager) write
  # "Eröffnungssaldo". Names from exports in other languages belong here too.
  # Not an I18n lookup: the name comes from the program that wrote the file,
  # not from the importing user's locale, so every known name must match.
  OPENING_BALANCE_PAYEES = [ "Opening Balance", "Eröffnungssaldo" ].freeze

  # Investment action types that create Trade records (buy or sell shares).
  BUY_LIKE_ACTIONS  = %w[Buy ReinvDiv Cover CvrShrt].freeze
  SELL_LIKE_ACTIONS = %w[Sell ShtSell].freeze
  TRADE_ACTIONS     = (BUY_LIKE_ACTIONS + SELL_LIKE_ACTIONS).freeze

  # Investment action types that create Transaction records.
  # "Cash" amounts are signed: a negative one is money leaving the account.
  INFLOW_TRANSACTION_ACTIONS  = %w[Div IntInc XIn ContribX CGLong CGMid CGShort RtrnCap MiscInc Cash].freeze
  OUTFLOW_TRANSACTION_ACTIONS = %w[XOut WithdrwX MiscExp MargInt].freeze

  # Actions that also move their cash to or from another account, with the
  # transfer each one is read as in addition to the action without the "X".
  # The other account's side comes only from that account's own section.
  TRANSFER_BY_ACTION = {
    **%w[BuyX CvrShrtX MiscExpX MargIntX].index_with("XIn"),
    **%w[SellX ShtSellX DivX IntIncX CGLongX CGMidX CGShortX RtrnCapX MiscIncX].index_with("XOut")
  }.freeze

  # An apostrophe year more than this many years ahead is read as 19xx.
  MAX_YEARS_AHEAD = 50

  # Sections that hold lists rather than an account's transactions.
  NON_ACCOUNT_TYPES = %w[Tag Cat Class Security Prices Memorized Budget].freeze

  # Account sections of a type outside TRANSACTION_TYPES are read as this type.
  FALLBACK_ACCOUNT_TYPE = "Bank"

  ParsedTransaction = Struct.new(
    :date, :amount, :payee, :memo, :category, :tags, :check_num, :cleared,
    :split, :split_lines, :account_name, :account_type,
    keyword_init: true
  )

  ParsedSplitLine = Struct.new(:category, :tags, :amount, :memo, keyword_init: true)
  ParsedAccount = Struct.new(:name, :account_type, :description, keyword_init: true)

  ParsedCategory = Struct.new(:name, :description, :income, keyword_init: true)
  ParsedTag      = Struct.new(:name, :description, keyword_init: true)

  ParsedSecurity = Struct.new(:name, :ticker, :security_type, keyword_init: true)

  ParsedInvestmentTransaction = Struct.new(
    :date, :action, :security_name, :security_ticker,
    :price, :qty, :amount, :transfer_amount, :memo, :payee, :category, :tags, :account_name, :account_type,
    keyword_init: true
  )

  # ------------------------------------------------------------------
  # Public API
  # ------------------------------------------------------------------

  # Transcodes raw file bytes to UTF-8.
  # Quicken on Windows writes QIF files in a Windows code page that varies by region:
  #   Windows-1252 – North America, Western Europe
  #   Windows-1250 – Central/Eastern Europe (Poland, Czech Republic, Hungary, …)
  #
  # We try each encoding with undef: :raise so we only accept an encoding when
  # every byte in the file is defined in that code page.  Windows-1252 has five
  # undefined byte values (0x81, 0x8D, 0x8F, 0x90, 0x9D); if any are present we
  # fall through to Windows-1250 which covers those slots differently.
  FALLBACK_ENCODINGS = %w[Windows-1252 Windows-1250].freeze

  def self.normalize_encoding(content)
    return content if content.nil?

    binary = content.b  # Force ASCII-8BIT; never raises on invalid bytes

    utf8_attempt = binary.dup.force_encoding("UTF-8")
    return utf8_attempt if utf8_attempt.valid_encoding?

    FALLBACK_ENCODINGS.each do |encoding|
      begin
        return binary.encode("UTF-8", encoding)
      rescue Encoding::UndefinedConversionError
        next
      end
    end

    # Last resort: replace any remaining undefined bytes rather than raise
    binary.encode("UTF-8", "Windows-1252", invalid: :replace, undef: :replace, replace: "")
  end

  # Returns true if the content looks like a valid QIF file.
  def self.valid?(content)
    return false if content.blank?

    binary = content.b
    binary.include?("!Type:")
  end

  # Returns the transaction account type string (e.g. "CCard", "Bank", "Invst").
  # Skips sections that are not account data (NON_ACCOUNT_TYPES); unknown
  # account types are returned as FALLBACK_ACCOUNT_TYPE.
  def self.account_type(content)
    return nil if content.blank?

    content.scan(/^!Type:(.+)/i).flatten
           .filter_map { |type| section_account_type(type) }
           .first
  end

  # Returns the distinct account section types (as written in the file) that
  # are not in TRANSACTION_TYPES and are read as FALLBACK_ACCOUNT_TYPE.
  def self.unknown_account_types(content)
    return [] unless valid?(content)

    content = normalize_encoding(content)

    content.scan(/^!Type:(.+)/i).flatten.map(&:strip).uniq.select do |type|
      known_type(type, NON_ACCOUNT_TYPES).nil? && known_type(type, TRANSACTION_TYPES).nil?
    end
  end

  # Returns "MDY" or "DMY" when the file declares its date order with an
  # "!Option:MDY" or "!Option:DMY" line, otherwise nil.
  def self.date_order(content)
    return nil if content.blank?

    content = normalize_encoding(content)
    content = normalize_line_endings(content).delete_prefix("\uFEFF")

    content.match(/^!Option:(MDY|DMY)[ \t]*$/i)&.captures&.first&.upcase
  end

  # Parses all transactions from the file, excluding the Opening Balance entry.
  # Returns an array of ParsedTransaction structs.
  def self.parse(content, date_format: "%m/%d/%Y")
    return [] unless valid?(content)

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    transaction_sections(content).select { |section| GENERIC_TRANSACTION_TYPES.include?(section[:type]) }.flat_map do |section|
      parse_records(section[:content]).filter_map do |record|
        build_transaction(
          record,
          date_format: date_format,
          account: section[:account],
          account_type: section[:type]
        )
      end
    end
  end

  # Returns the opening balance entry from the QIF file, if present.
  # In Quicken's QIF format, the first transaction of a bank/cash account is often
  # an "Opening Balance" record with payee "Opening Balance" (see
  # OPENING_BALANCE_PAYEES).  This entry is NOT a real transaction – it is the
  # account's starting balance.
  #
  # Returns a hash { date: Date, amount: BigDecimal } or nil.
  def self.parse_opening_balance(content, date_format: "%m/%d/%Y")
    parse_opening_balances(content, date_format: date_format).first&.slice(:date, :amount)
  end

  # Returns opening balance entries keyed by the QIF account metadata for
  # multi-account QIF exports, or a single metadata-less result for legacy files.
  def self.parse_opening_balances(content, date_format: "%m/%d/%Y")
    return [] unless valid?(content)

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    transaction_sections(content).filter_map do |section|
      # An investment record with an action is imported as an entry, which already
      # carries the money.
      record = parse_records(section[:content]).find do |r|
        opening_balance_record?(r) && !(section[:type] == "Invst" && r["N"].present?)
      end
      next unless record

      date   = parse_qif_date(record["D"], date_format: date_format)
      amount = parse_qif_amount(record["T"] || record["U"])
      next unless date && amount

      {
        account_name: section[:account]&.name,
        account_type: section[:type],
        date: Date.parse(date),
        amount: amount.to_d
      }
    end
  end

  # Parses categories from the !Type:Cat section.
  # Returns an array of ParsedCategory structs.
  def self.parse_categories(content)
    return [] if content.blank?

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    section = extract_section(content, "Cat")
    return [] unless section

    parse_records(section).filter_map do |record|
      next unless record["N"].present?

      ParsedCategory.new(
        name:        record["N"],
        description: record["D"],
        income:      record.key?("I") && !record.key?("E")
      )
    end
  end

  # Parses tags from the !Type:Tag section.
  # Returns an array of ParsedTag structs.
  def self.parse_tags(content)
    return [] if content.blank?

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    section = extract_section(content, "Tag")
    return [] unless section

    parse_records(section).filter_map do |record|
      next unless record["N"].present?

      ParsedTag.new(
        name:        record["N"],
        description: record["D"]
      )
    end
  end

  def self.parse_accounts(content)
    return [] if content.blank?

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    content.scan(/^!Account[^\n]*\n(.*?)(?=^!Account|^!Type:|\z)/mi).flat_map do |captures|
      parse_records(captures[0]).filter_map { |record| build_account(record) }
    end
  end

  # Parses all !Type:Security sections and returns an array of ParsedSecurity structs.
  # Each security in a QIF file gets its own !Type:Security header, so we scan
  # for all occurrences rather than just the first.
  def self.parse_securities(content)
    return [] if content.blank?

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    securities = []

    content.scan(/^!Type:Security[^\n]*\n(.*?)(?=^!Type:|\z)/mi) do |captures|
      parse_records(captures[0]).each do |record|
        next unless record["N"].present? && record["S"].present?

        securities << ParsedSecurity.new(
          name:          record["N"].strip,
          ticker:        record["S"].strip,
          security_type: record["T"]&.strip
        )
      end
    end

    securities
  end

  # Parses investment transactions from the !Type:Invst section.
  # Uses the !Type:Security sections to resolve security names to tickers.
  # Returns an array of ParsedInvestmentTransaction structs.
  def self.parse_investment_transactions(content, date_format: "%m/%d/%Y")
    return [] unless valid?(content)

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    ticker_by_name = parse_securities(content).each_with_object({}) { |s, h| h[s.name] = s.ticker }

    transaction_sections(content).select { |section| section[:type] == "Invst" }.flat_map do |section|
      parse_records(section[:content]).filter_map do |record|
        build_investment_transaction(
          record,
          ticker_by_name,
          date_format: date_format,
          account: section[:account],
          account_type: section[:type]
        )
      end
    end
  end

  # Splits an investment transaction that moves its cash to or from another
  # account into the action itself and the transfer. Any other transaction is
  # returned alone.
  def self.split_transfer(transaction)
    transfer_action = TRANSFER_BY_ACTION[transaction.action]
    return [ transaction ] unless transfer_action

    action = transaction.dup
    action.action = transaction.action.delete_suffix("X")

    transfer = ParsedInvestmentTransaction.new(
      date:         transaction.date,
      action:       transfer_action,
      amount:       transaction.transfer_amount || transaction.amount,
      memo:         transaction.memo,
      category:     "",
      tags:         [],
      account_name: transaction.account_name,
      account_type: transaction.account_type
    )

    [ action, transfer ]
  end

  # ------------------------------------------------------------------
  # Private helpers
  # ------------------------------------------------------------------

  def self.normalize_line_endings(content)
    content.gsub(/\r\n/, "\n").gsub(/\r/, "\n")
  end
  private_class_method :normalize_line_endings

  # Extracts the raw text of a named section (everything after its !Type: header
  # up to the next !Type: header or end-of-file).
  def self.extract_section(content, type_name)
    escaped = Regexp.escape(type_name)
    pattern = /^!Type:#{escaped}[^\n]*\n(.*?)(?=^!Type:|\z)/mi
    content.match(pattern)&.captures&.first
  end
  private_class_method :extract_section

  def self.transaction_sections(content)
    sections = []
    current_account = nil
    lines = content.lines
    index = 0

    while index < lines.length
      line = lines[index]

      if line.match?(/^!Account/i)
        section_content, index = collect_section_lines(lines, index + 1)
        current_account = parse_records(section_content).filter_map { |record| build_account(record) }.first
        next
      end

      if (match = line.match(/^!Type:(.+)/i))
        type = section_account_type(match[1])
        section_content, index = collect_section_lines(lines, index + 1)

        if type
          sections << {
            type: type,
            account: current_account,
            content: section_content
          }
        end

        next
      end

      index += 1
    end

    sections
  end
  private_class_method :transaction_sections

  # Maps a "!Type:" value to its TRANSACTION_TYPES entry, ignoring case and
  # surrounding spaces. Returns nil for blank values and NON_ACCOUNT_TYPES and
  # FALLBACK_ACCOUNT_TYPE for any other type.
  def self.section_account_type(raw_type)
    type = raw_type.to_s.strip
    return nil if type.empty? || known_type(type, NON_ACCOUNT_TYPES)

    known_type(type, TRANSACTION_TYPES) || FALLBACK_ACCOUNT_TYPE
  end
  private_class_method :section_account_type

  # The "T" type of an "!Account" record overrides the type of the sections
  # that follow it, so only a standard type (matched regardless of case) is
  # kept. Any other value is dropped and the section type applies.
  def self.standard_account_type(raw_type)
    type = raw_type.to_s.strip
    known_type(type, TRANSACTION_TYPES) unless type.empty?
  end
  private_class_method :standard_account_type

  def self.known_type(type, types)
    types.find { |known| known.casecmp?(type.strip) }
  end
  private_class_method :known_type

  def self.collect_section_lines(lines, index)
    section_lines = []

    while index < lines.length && !lines[index].match?(/^!(?:Account|Type:)/i)
      section_lines << lines[index]
      index += 1
    end

    [ section_lines.join, index ]
  end
  private_class_method :collect_section_lines

  def self.build_account(record)
    return nil if record["N"].blank?

    ParsedAccount.new(
      name: record["N"].strip,
      account_type: standard_account_type(record["T"]),
      description: record["D"]&.strip
    )
  end
  private_class_method :build_account

  # Splits a section into an array of field-code => value hashes.
  # Single-letter codes with no value (e.g. "I", "E", "T") are stored with nil.
  # Split transactions (multiple S/$/E lines) are flagged and retain ordered
  # split line data so Quicken splits can be imported as Sure splits.
  def self.parse_records(section_content)
    records = []
    current = {}

    section_content.each_line do |line|
      line = line.chomp
      next if line.blank?

      if line == "^"
        records << current unless current.empty?
        current = {}
      else
        code  = line[0]
        value = line[1..]&.strip
        next unless code

        case code
        when "S"
          current["_split"] = true
          (current["_split_lines"] ||= []) << { "category" => value.presence }
        when "$"
          current["_split_lines"]&.last&.[]=("amount", value.presence)
        when "E"
          current["_split_lines"]&.last&.[]=("memo", value.presence)
        end

        # Flag fields like "I" (income) and "E" (expense) have no meaningful value
        current[code] = value.presence
      end
    end

    records << current unless current.empty?
    records
  end
  private_class_method :parse_records

  def self.opening_balance_record?(record)
    OPENING_BALANCE_PAYEES.include?(record["P"]&.strip)
  end
  private_class_method :opening_balance_record?

  def self.build_transaction(record, date_format: "%m/%d/%Y", account: nil, account_type: nil)
    # "Opening Balance" is a Quicken convention for the account's starting balance –
    # it is not a real transaction and must not be imported as one.
    return nil if opening_balance_record?(record)

    raw_date   = record["D"]
    raw_amount = record["T"] || record["U"]

    return nil unless raw_date.present? && raw_amount.present?

    date   = parse_qif_date(raw_date, date_format: date_format)
    amount = parse_qif_amount(raw_amount)

    return nil unless date && amount

    category, tags = parse_category_and_tags(record["L"])
    split_lines = build_split_lines(record["_split_lines"])

    ParsedTransaction.new(
      date:      date,
      amount:    amount,
      payee:     record["P"],
      memo:      record["M"],
      category:  category,
      tags:      tags,
      check_num: record["N"],
      cleared:   record["C"],
      split:     record["_split"] == true,
      split_lines: split_lines,
      account_name: account&.name,
      account_type: account&.account_type.presence || account_type
    )
  end
  private_class_method :build_transaction

  def self.build_split_lines(lines)
    Array(lines).filter_map do |line|
      amount = parse_qif_amount(line["amount"])
      next unless amount

      category, tags = parse_category_and_tags(line["category"])

      ParsedSplitLine.new(
        category: category,
        tags:     tags,
        amount:   amount,
        memo:     line["memo"]
      )
    end
  end
  private_class_method :build_split_lines

  # Separates the category name from any tag(s) appended with a "/" delimiter.
  # Transfer accounts are wrapped in brackets – treated as no category.
  #
  # Examples:
  #   "Food & Dining"              → ["Food & Dining", []]
  #   "Food & Dining/EUROPE2025"   → ["Food & Dining", ["EUROPE2025"]]
  #   "[TD - Chequing]"            → ["", []]
  def self.parse_category_and_tags(l_field)
    return [ "", [] ] if l_field.blank?

    # Transfer account reference
    return [ "", [] ] if l_field.start_with?("[")

    # Quicken uses "--Split--" as a placeholder category for split transactions
    return [ "", [] ] if l_field.strip.match?(/\A--Split--\z/i)

    parts    = l_field.split("/", 2)
    category = parts[0].strip
    tags     = parts[1].present? ? parts[1].split(":").map(&:strip).reject(&:blank?) : []

    [ category, tags ]
  end
  private_class_method :parse_category_and_tags

  # Normalizes a QIF date string into a standard format that Date.strptime can
  # handle.  QIF files use Quicken-specific conventions:
  #
  #   - Apostrophe as year separator:  6/ 4'20  or  6/ 4'2020
  #   - Optional spaces around components:  6/ 4'20  →  6/4/20
  #   - Dot separators:  04.06.2020
  #   - Dash separators:  04-06-2020
  #   - Month-name separators:  26 Jan 2026  (Amex-style "dd mmm yyyy")
  #
  # This method:
  #   1. Strips whitespace
  #   2. Replaces the Quicken apostrophe with the file's date separator
  #   3. Collapses whitespace (removes it for numeric dates; keeps single
  #      spaces for month-name dates since the space IS the separator)
  #   4. Expands 2-digit years to 4-digit (00-99 → 2000-2099, capped at the current
  #      year; Quicken writes 20xx years with an apostrophe, so those may be later)
  #   5. Returns a cleaned date string suitable for Date.strptime
  def self.normalize_qif_date(date_str)
    return nil if date_str.blank?

    s = date_str.strip

    latest_year = Date.current.year

    # Replace Quicken apostrophe year separator with the preceding separator
    if s.include?("'")
      latest_year += MAX_YEARS_AHEAD
      sep = s.match(%r{[/.\-]})&.to_s || "/"
      s = s.gsub("'", sep)
    end

    # Whitespace handling depends on the date style:
    #   - Month-name dates (e.g. "26 Jan 2026") use spaces as the field
    #     separator, so collapse multiples to a single space.
    #   - Numeric dates (e.g. Quicken's padded "6/ 4/20") use / . or - as
    #     separators and may carry stray padding spaces, so strip them.
    if s.match?(/[A-Za-z]/)
      s = s.gsub(/\s+/, " ").strip
    else
      s = s.gsub(/\s+/, "")
    end

    # Expand 2-digit year at end to 4-digit, but only when the string doesn't
    # already contain a 4-digit number (which would be a full year).
    if !s.match?(/\d{4}/) && (m = s.match(%r{\A(.+[/.\- ])(\d{2})\z}))
      short_year = m[2].to_i
      full_year  = 2000 + short_year
      full_year -= 100 if full_year > latest_year
      s = "#{m[1]}#{full_year}"
    end

    s
  end
  private_class_method :normalize_qif_date

  # Parses a QIF date string into an ISO 8601 date string using the given
  # strptime format.  The date is first normalized (apostrophe → separator,
  # 2-digit year expansion, whitespace removal) before parsing.
  #
  # +date_format+ should be a strptime format string such as "%m/%d/%Y" or
  # "%d.%m.%Y".  Defaults to "%m/%d/%Y" (US convention) for backwards
  # compatibility.
  # Attempts to parse a raw QIF date string with the given format.
  # Returns the parsed ISO 8601 date string, or nil if parsing fails.
  def self.try_parse_date(date_str, date_format: "%m/%d/%Y")
    normalized = normalize_qif_date(date_str)
    return nil unless normalized

    Date.strptime(normalized, date_format).iso8601
  rescue Date::Error, ArgumentError
    nil
  end

  private_class_method def self.parse_qif_date(date_str, date_format: "%m/%d/%Y")
    try_parse_date(date_str, date_format: date_format)
  end

  # Extracts all raw date strings from D-fields in every transaction section.
  # Skips metadata sections (Cat, Tag, Security) where D means "description".
  # Used by Import.detect_date_format to sample dates before parsing.
  def self.extract_raw_dates(content)
    return [] if content.blank?

    content = normalize_encoding(content)
    content = normalize_line_endings(content)

    transaction_sections(content).flat_map { |section| section[:content].scan(/^D(.+)$/i).flatten }
                        .map { |d| normalize_qif_date(d) }
                        .compact
  end

  # Strips thousands separators and returns a clean decimal string.
  #
  # QIF amounts follow the exporting program's locale. A comma is the decimal
  # mark when only one or two digits follow it ("12,50") or when it comes after
  # a dot ("1.234,56"); the dots are then thousands separators. Otherwise commas
  # are thousands separators ("1,234.56", "1,234").
  def self.parse_qif_amount(amount_str)
    return nil if amount_str.blank?

    cleaned = amount_str.strip
    cleaned = decimal_comma?(cleaned) ? cleaned.delete(".").tr(",", ".") : cleaned.delete(",")
    cleaned =~ /\A-?\d+\.?\d*\z/ ? cleaned : nil
  end
  private_class_method :parse_qif_amount

  def self.decimal_comma?(amount_str)
    last_comma = amount_str.rindex(",")
    return false unless last_comma

    last_dot = amount_str.rindex(".")
    amount_str.match?(/,\d{1,2}\z/) || (last_dot.present? && last_comma > last_dot)
  end
  private_class_method :decimal_comma?

  # Builds a ParsedInvestmentTransaction from a raw record hash.
  # ticker_by_name maps security names (N field in !Type:Security) to tickers (S field).
  def self.build_investment_transaction(record, ticker_by_name, date_format: "%m/%d/%Y", account: nil, account_type: nil)
    action = record["N"]&.strip
    return nil unless action.present?

    raw_date = record["D"]
    return nil unless raw_date.present?

    date = parse_qif_date(raw_date, date_format: date_format)
    return nil unless date

    security_name   = record["Y"]&.strip
    security_ticker = ticker_by_name[security_name] || security_name

    price  = parse_qif_amount(record["I"])
    qty    = parse_qif_amount(record["Q"])
    amount = parse_qif_amount(record["T"] || record["U"])

    category, tags = parse_category_and_tags(record["L"]&.sub(%r{/?\|\[[^\]]*\]}, ""))

    ParsedInvestmentTransaction.new(
      date:            date,
      action:          action,
      security_name:   security_name,
      security_ticker: security_ticker,
      price:           price,
      qty:             qty,
      amount:          amount,
      transfer_amount: parse_qif_amount(record["$"]),
      memo:            record["M"]&.strip,
      payee:           record["P"]&.strip,
      category:        category,
      tags:            tags,
      account_name:    account&.name,
      account_type:    account&.account_type.presence || account_type
    )
  end
  private_class_method :build_investment_transaction
end
