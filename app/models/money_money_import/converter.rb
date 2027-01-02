# Converts a MoneyMoney database into the records Family::DataImporter imports.
#
# MoneyMoney's schema is flat: `transactions` carries the account and category
# as rowid keys, `categories` hangs off `category_groups`, and rules and budgets
# are embedded in `categories` (see MoneyMoneyImport::Userdata and
# MoneyMoneyImport::RuleParser). Everything is emitted as source ids prefixed
# with "mm-", so a record can never be mistaken for one from another importer,
# and the MoneyMoney rowid survives as the Sure external id.
class MoneyMoneyImport::Converter
  # MoneyMoney's account type codes. Codes 2, 4, 5 and 7 are pinned by the data
  # in a real database (Bausparvertrag/Savings -> 2, Baudarlehen -> 4,
  # PayPal -> 5, the securities depot with portfolio = 1 -> 7). Codes 0 and 1
  # both appear on checking-style accounts and are mapped to Depository; see
  # the plan's risk 1, which asks for this to be confirmed in the app UI.
  ACCOUNTABLE_BY_TYPE = {
    0 => "Depository",
    1 => "Depository",
    2 => "Depository",
    3 => "Depository",
    4 => "Loan",
    5 => "CreditCard",
    6 => "OtherAsset",
    7 => "Investment"
  }.freeze

  DEFAULT_ACCOUNTABLE = "Depository".freeze

  # MoneyMoney signs a booking from the account's point of view (an expense is
  # negative); Sure signs it from the family's (an outflow is positive). Every
  # amount therefore crosses the boundary with its sign flipped, transactions
  # and balances alike.
  LIABILITY_ACCOUNTABLES = %w[CreditCard Loan OtherLiability].freeze

  # Joins the payee and the payment's own text, the way a synced payment names its row.
  NAME_SEPARATOR = " - "
  # entries.name is a varchar(255); the combined name has to fit it.
  NAME_LIMIT = 255
  NAME_ELLIPSIS = "…"
  # A booking can carry neither a payee nor a purpose.
  UNNAMED = "(ohne Namen)"

  def self.source_id(kind, rowid)
    "mm-#{kind}-#{rowid}"
  end

  def initialize(source, family:)
    @source = source
    @family = family
  end

  # Every record, in the order Family::DataImporter needs: accounts,
  # categories and merchants first, then the records that reference them.
  def records
    categories = category_records
    accounts = account_records
    merchants = merchant_records
    transactions = transaction_records
    rules = rule_records
    budgets = budget_records

    accounts + categories + merchants + transactions + rules + budgets
  end

  def summary
    # rule_records fills the counters below; call it first so they are current.
    emitted_rules = rule_records.size

    {
      "accounts" => account_rows.size,
      "categories" => category_rows.size,
      "transactions" => transaction_rows.size,
      # What is actually emitted, not what the source has: a rule commented out
      # end to end produces no record.
      "rules" => emitted_rules,
      "budgets" => budget_rows.size,
      # MoneyMoney's only planned-payment table (payments, 6 rows in the sample)
      # stores a single due date and no recurrence interval, so there is no
      # frequency to import. Counted so the gap is visible rather than silent.
      "recurring_skipped" => recurring_row_count,
      "rules_skipped_fields" => skipped_rule_field_count,
      # Operands Sure cannot express: local_account patterns, and patterns that
      # are only wildcards (Sure requires a value for every operator).
      "rules_dropped" => rules_dropped_count,
      # Sure forbids nested compounds, so a nested MoneyMoney expression is
      # flattened to one level. Counted because that changes its meaning.
      "rules_flattened" => rules_flattened_count,
      "rules_negated" => rules_negated_count,
      "rules_operands_dropped" => rules_operands_dropped_count,
      # Rules imported inactive because their condition is not what MoneyMoney
      # wrote: a required operand Sure cannot express, a regex its database
      # refuses, or a nested group with a different operator. Active would mean
      # categorising bookings the source never meant.
      "rules_inactive" => rules_inactive_count
    }
  end

  private
    def account_rows
      @account_rows ||= @source.rows(<<~SQL)
        SELECT a.rowid AS rowid, a.name, a.currency, a.type, a.portfolio,
               a.iban, a.bic, a.account, a.owner,
               b.name AS bank_name,
               (SELECT v.initial_balance FROM balances v
                 WHERE v.account_key = a.rowid
                   AND v.timestamp < (SELECT MIN(t.timestamp) FROM transactions t
                                       WHERE t.local_account_key = a.rowid)
                 ORDER BY v.timestamp DESC LIMIT 1) AS opening_balance,
               a.initial_balance
        FROM accounts a
        LEFT JOIN banks b ON b.rowid = a.bank_key
        ORDER BY a.sort, a.rowid
      SQL
    end

    def category_rows
      # c.userdata is a binary blob and c.rules is long text; neither is used
      # here, and selecting a blob would put invalid UTF-8 into the CSV stream.
      @category_rows ||= @source.rows(<<~SQL)
        SELECT c.rowid AS rowid, c.name, c.color, c.type, c.group_key
        FROM categories c
        ORDER BY c.group_key, c.sort, c.rowid
      SQL
    end

    def group_rows
      @group_rows ||= @source.rows("SELECT rowid, name, color FROM category_groups ORDER BY sort, rowid")
    end

    def transaction_rows
      @transaction_rows ||= @source.rows(<<~SQL)
        SELECT rowid, local_account_key, amount, currency, timestamp, name,
               unformatted_purpose AS purpose, comment, category_key, splitted,
               split_key, booked, checkmark, account AS counterpart_account,
               eref, mref, kref, cred, dept, rtcd, rtrn, pn, seq
        FROM transactions
        WHERE splitted <> 2
        ORDER BY timestamp, rowid
      SQL
    end

    def split_child_rows
      @split_child_rows ||= @source.rows(<<~SQL)
        SELECT rowid, local_account_key, amount, currency, timestamp, name,
               unformatted_purpose AS purpose, comment, category_key, splitted,
               split_key, account AS counterpart_account
        FROM transactions
        WHERE splitted = 2
        ORDER BY split_key, rowid
      SQL
    end

    def rule_rows
      @rule_rows ||= @source.rows(<<~SQL)
        SELECT c.rowid AS rowid, c.name, c.rules, c.sort, g.name AS group_name
        FROM categories c
        LEFT JOIN category_groups g ON g.rowid = c.group_key
        WHERE length(c.rules) > 0
        ORDER BY c.group_key, c.sort, c.rowid
      SQL
    end

    def budget_rows
      # userdata is a binary blob, so it is read as hex: CSV cannot carry the
      # raw bytes (they are not valid UTF-8).
      @budget_rows ||= @source.rows(<<~SQL)
        SELECT c.rowid AS rowid, c.name, hex(c.userdata) AS userdata_hex
        FROM categories c
        WHERE c.userdata IS NOT NULL
        ORDER BY c.rowid
      SQL
    end

    def recurring_rows
      # payments.data is a binary blob holding payee/IBAN/amount and a single
      # scheduled date; no recurrence interval is stored anywhere, so a Sure
      # recurrence_rules row cannot be derived from it (see the mapping).
      @recurring_rows ||= @source.rows("SELECT rowid FROM payments ORDER BY rowid")
    end

    def recurring_row_count
      recurring_rows.size
    end

    def skipped_rule_field_count
      rule_rows.sum { |row| MoneyMoneyImport::RuleParser.unsupported_fields(row["rules"].to_s).size }
    end

    def account_records
      account_rows.map do |row|
        accountable = ACCOUNTABLE_BY_TYPE.fetch(row["type"].to_i, DEFAULT_ACCOUNTABLE)
        # Sure writes this as an opening anchor and then adds the imported
        # entries on top, so it must be the balance *before* the first imported
        # booking, not the latest one: using the latest would count every
        # booking twice. Falls back to MoneyMoney's own opening value.
        balance = row["opening_balance"].presence || row["initial_balance"]
        balance = sure_balance(balance, accountable)

        {
          "type" => "Account",
          "data" => {
            "id" => self.class.source_id("account", row["rowid"]),
            "name" => row["name"].presence || UNNAMED,
            "currency" => row["currency"].presence,
            "balance" => balance.to_s,
            "cash_balance" => balance.to_s,
            "accountable_type" => accountable,
            "accountable" => {},
            "institution_name" => row["bank_name"].presence,
            # The IBAN is the only proof of identity shared with a bank-synced
            # account: MoneyMoney names the same account differently
            # (`Savings` vs `Sparkonto`), and matching on the name created
            # duplicate accounts. `accounts` still has no column for it, so it
            # travels in the record and is compared before an account is made.
            "iban" => row["iban"].presence,
            "account_number" => row["account"].presence,
            "bic" => row["bic"].presence,
            # `notes` keeps the same facts for humans reading the account.
            "notes" => notes_for(row),
            "status" => "active"
          }
        }
      end
    end

    def notes_for(row)
      details = [ row["iban"].presence && "IBAN #{row['iban']}",
                  row["bic"].presence && "BIC #{row['bic']}",
                  row["account"].presence && "Konto #{row['account']}",
                  row["owner"].presence && "Inhaber #{row['owner']}" ].compact
      details.empty? ? nil : details.join(" · ")
    end

    def category_records
      records = group_rows.map do |group|
        {
          "type" => "Category",
          "data" => {
            "id" => self.class.source_id("group", group["rowid"]),
            "name" => category_name(group),
            # Sure's Category#inherit_color_from_parent overwrites a
            # subcategory's colour with its parent's, so only the group's colour
            # survives; MoneyMoney's per-category colours are lost by design.
            "color" => group["color"].presence,
            "classification_unused" => "expense"
          }
        }
      end

      records + category_rows.map do |row|
        group_key = row["group_key"].to_i
        {
          "type" => "Category",
          "data" => {
            "id" => self.class.source_id("category", row["rowid"]),
            "name" => category_name(row),
            # MoneyMoney is exactly two levels deep, which is exactly what
            # Sure allows, so a group is the parent and nothing is flattened.
            "parent_id" => group_key.zero? ? nil : self.class.source_id("group", group_key),

            "color" => row["color"].presence,
            "classification_unused" => "expense"
          }
        }
      end
    end

    def transaction_records
      records = transaction_rows.map { |row| transaction_record(row) }

      children = split_child_rows.group_by { |row| row["split_key"].to_s }
      records.each do |record|
        key = record.dig("data", "split_key")
        next if key.blank?

        lines = (children[key] || []).map { |row| split_line(row) }
        record["data"]["split_lines"] = lines if lines.any?
        record["data"].delete("split_key")
      end
    end

    def transaction_record(row)
      name, notes = name_and_notes(row)

      {
        "type" => "Transaction",
        "data" => {
          "id" => self.class.source_id("transaction", row["rowid"]),
          "account_id" => self.class.source_id("account", row["local_account_key"]),
          "date" => date_for(row["timestamp"]),
          "amount" => sure_amount(row["amount"]),
          "currency" => row["currency"].presence,
          "name" => name,
          "notes" => notes,
          "merchant_id" => merchant_source_id(row),
          "category_id" => category_source_id(row["category_key"]),
          "kind" => "standard",
          # The rowid lets a later import find this booking again instead of
          # importing a second copy of it.
          "extra" => { "moneymoney" => { "transaction_id" => row["rowid"].to_s } },
          "import_locked" => true,
          "split_key" => row["splitted"].to_i == 1 ? row["split_key"].to_s : nil
        }
      }
    end

    def split_line(row)
      name, notes = name_and_notes(row)

      {
        "id" => self.class.source_id("transaction", row["rowid"]),
        "amount" => sure_amount(row["amount"]),
        "currency" => row["currency"].presence,
        "name" => name,
        "notes" => notes,
        "merchant_id" => merchant_source_id(row),
        "category_id" => category_source_id(row["category_key"])
      }
    end

    # MoneyMoney splits a booking into the payee (`name`) and the payment's own
    # text (`purpose`) — the same two halves a synced payment carries, only
    # under different column names. Neither half is a usable title alone: the
    # purpose is often pure bookkeeping ("Kundennummer: …"), and the payee
    # alone collapses every invoice from one issuer into one name.
    #
    # A move between the account's own accounts keeps the purpose by itself:
    # the payee there is us, and the entry's account column already says which
    # side it is. A bank decides that case from the counterparty IBAN, and so does
    # this converter — see #own_account?.
    #
    # When the purpose does not fit the name column, the payee stays whole and
    # the purpose is cut, and the full text goes to the notes so nothing is
    # lost: the cut part is exactly the invoice number a person looks for.
    #
    # @return [Array(String, String|nil)] the entry name and, when it had to be
    #   cut out of the name, the full purpose for the notes
    def entry_name(row)
      own = own_account?(row)
      payee = own ? nil : row["name"].to_s.strip
      description = row["purpose"].to_s.strip

      # Dropping the own payee leaves nothing when the booking has no purpose
      # either, so the payee is the only label there is.
      return [ row["name"].to_s.strip.presence || UNNAMED, nil ] if own && description.blank?
      return [ UNNAMED, nil ] if payee.blank? && description.blank?
      return [ description, nil ] if payee.blank?
      # MoneyMoney's purpose is the bank's own text and often shouted in caps,
      # while the payee is the name a person curated: keep that one.
      return [ payee, nil ] if payee.casecmp?(description)
      return [ payee, nil ] if description.blank?

      room = NAME_LIMIT - payee.length - NAME_SEPARATOR.length
      return [ cut(payee), description ] if room < 1
      return [ "#{payee}#{NAME_SEPARATOR}#{description}", nil ] if description.length <= room

      [ "#{payee}#{NAME_SEPARATOR}#{cut(description, room)}", description ]
    end

    # Keeps `length - 1` characters and marks the cut, so the result fits in
    # `length`.
    def cut(text, length = NAME_LIMIT)
      "#{text[0, length - 1]}#{NAME_ELLIPSIS}"
    end

    def name_and_notes(row)
      name, overflowed_purpose = entry_name(row)

      [ name, notes_for_transaction(row, purpose: overflowed_purpose) ]
    end

    # The notes hold what the name cannot: the reference fields MoneyMoney keeps
    # beside the booking, and the purpose only when the name had to cut it —
    # otherwise the same sentence would appear twice.
    def notes_for_transaction(row, purpose: nil)
      parts = []
      parts << purpose if purpose.present?
      parts << "Kommentar: #{row['comment']}" if row["comment"].present?
      parts << "Referenz: #{row['eref']}" if row["eref"].present?
      parts << "Mandat: #{row['mref']}" if row["mref"].present?
      parts.empty? ? nil : parts.join("\n")
    end

    # One merchant per distinct payee, the way a provider sync gives each payee
    # one. A blank payee has nothing to name a merchant by, and a move between
    # our own accounts is a transfer: a merchant named after one's own account
    # is noise in the merchant list. That is the own-account
    # guard, applied with the only signal this export carries.
    def merchant_records
      @merchant_records ||= begin
        payees = {}
        (transaction_rows + split_child_rows).each do |row|
          payee = row["name"].to_s.strip
          next if payee.blank? || own_account?(row)

          payees[payee.downcase] ||= payee
        end

        payees.map do |downcased, payee|
          {
            "type" => "Merchant",
            "data" => {
              "id" => self.class.source_id("merchant", downcased),
              "name" => payee
            }
          }
        end
      end
    end

    def merchant_source_id(row)
      payee = row["name"].to_s.strip
      return nil if payee.blank? || own_account?(row)

      self.class.source_id("merchant", payee.downcase)
    end

    # Is this booking a move between the family's own accounts?
    #
    # MoneyMoney stores the counterparty's account number in the booking
    # (`transactions.account`), which is the same signal a synced payment
    # reads off the counterparty IBAN: a counterparty that is one of the
    # export's own accounts means the row is a transfer, not a purchase — and
    # both legs of an internal transfer match.
    #
    # A booking that names an account number is decided by that number alone. If
    # the number is not ours this is a purchase, whatever the payee happens to be
    # called — a payee matching one of our account names must never turn a
    # foreign payment into a transfer. Only when the bank gave no usable number
    # (blank, or the email MoneyMoney stores for a wallet) does the payee become
    # the signal.
    #
    # Resolved once per conversion, so a family's accounts are read once.
    def own_account?(row)
      counterpart = normalize_account_number(row["counterpart_account"])
      return own_account_numbers.include?(counterpart) if account_identifier?(counterpart)

      name = row["name"].to_s.strip
      name.present? && own_account_names.include?(name.downcase)
    end

    # Whether a counterparty value is an account number at all: digits, or an IBAN.
    # A wallet is keyed by an email or handle ("user123@example.com"), which
    # identifies nothing about our own accounts. Counting any three digits as an
    # account number made `own_account?` treat such a wallet as foreign and skip
    # the account-name check it should have fallen back to.
    ACCOUNT_NUMBER = /\A[A-Za-z0-9]+\z/

    def account_identifier?(value)
      text = value.to_s.strip

      # An account number is letters and digits — "DE111", "111", an IBAN — while a
      # wallet's email or handle carries the punctuation that gives it away.
      text.match?(ACCOUNT_NUMBER) && text.scan(/\d/).size >= 3
    end

    def own_account_names
      @own_account_names ||= account_rows.filter_map { |row| row["name"].presence&.downcase }.to_set
    end

    # The export's own account identifiers, IBAN or short number. A value without
    # digits is the email or handle MoneyMoney keys a wallet by, not an account
    # number, so it cannot identify a transfer.
    def own_account_numbers
      @own_account_numbers ||= begin
        from_export = account_rows.flat_map { |row| [ row["iban"], row["account"] ] }

        from_export
          .filter_map { |value| normalize_account_number(value) }
          .select { |value| account_identifier?(value) }
          .to_set
      end
    end

    def normalize_account_number(value)
      normalized = value.to_s.gsub(/\s+/, "").downcase
      normalized.presence
    end

    # Sure stores an outflow as a positive amount; MoneyMoney stores it negative.
    # A string, because the record is JSON: a Float would lose cents on the way.
    def sure_amount(value)
      return value if value.blank?

      (-BigDecimal(value.to_s)).to_s("F")
    end

    # MoneyMoney reports a liability as a negative balance (what is owed); Sure
    # as a positive one. A missing balance stays missing, so the importer keeps
    # the column default instead of anchoring at zero.
    def sure_balance(value, accountable)
      return value if value.blank?

      LIABILITY_ACCOUNTABLES.include?(accountable) ? sure_amount(value) : value.to_s
    end

    def category_source_id(category_key)
      key = category_key.to_i
      key.zero? ? nil : self.class.source_id("category", key)
    end

    # MoneyMoney stores the booking date as a unix timestamp: an absolute
    # instant, not a calendar date. The day it books on is therefore the one
    # the family lives in -- the same date the importer and a provider sync
    # write. Reading it as a UTC date moved every late-evening booking one day
    # early for a family east of UTC, and the import then found no matching
    # bank row and duplicated it.
    def date_for(timestamp)
      seconds = timestamp.to_i
      return nil if seconds.zero?

      @family.local_date(Time.at(seconds)).iso8601
    end

    def rule_records
      @rule_records ||= begin
        @rules_dropped = 0
        @rules_flattened = 0
        @rules_negated = 0
        @rules_operands_dropped = 0
        @rules_inactive = 0

        rule_rows.filter_map do |row|
          expression = row["rules"].to_s
          next if expression.strip.empty?

          disabled = MoneyMoneyImport::RuleParser.disabled?(expression)

          # A rule commented out end to end has no condition left to import.
          next if MoneyMoneyImport::RuleParser.strip_comments(expression).strip.empty?

          begin
            conditions = MoneyMoneyImport::RuleParser.conditions(expression)
          rescue MoneyMoneyImport::RuleParser::SyntaxError => error
            raise RuleError, "#{row['name']}: #{error.message}"
          end

          # Nothing expressible survived (e.g. only a local_account pattern or
          # only wildcards), so there is no usable rule.
          if conditions.blank?
            @rules_dropped += 1
            next
          end

          @rules_flattened += 1 if MoneyMoneyImport::RuleParser.nested_compound?(expression)
          @rules_negated += MoneyMoneyImport::RuleParser.negated_terms(expression)
          @rules_operands_dropped += MoneyMoneyImport::RuleParser.unsupported_operands(expression)
          lossy = MoneyMoneyImport::RuleParser.lossy?(expression)
          @rules_inactive += 1 if lossy

          record = {
            "type" => "Rule",
            "data" => {
              "id" => self.class.source_id("rule", row["rowid"]),
              # MoneyMoney names the rule after the category it assigns.
              "name" => "MoneyMoney: #{row['name']}",
              "resource_type" => "transaction",
              # A commented-out expression is MoneyMoney's "rule disabled", and a
              # condition that is not the one the source wrote must not run.
              "active" => !disabled && !lossy,
              "effective_date" => nil,
              # MoneyMoney applies its rules in category order and stops at the
              # first match, so the exported sort becomes the position and every
              # imported rule stops processing further rules.
              "position" => row["sort"].to_i,
              "stop_processing" => true,
              "conditions" => conditions,
              "actions" => [
                # The category record this import creates for the same source
                # category, by the name it was created under: a blank source name
                # left the action empty, so the rule never categorised anything.
                { "action_type" => "set_transaction_category", "value" => category_name(row) }
              ]
            }
          }
          record
        end
      end
    end

    def rules_dropped_count = @rules_dropped.to_i

    def rules_flattened_count = @rules_flattened.to_i

    def rules_negated_count = @rules_negated.to_i

    def rules_operands_dropped_count = @rules_operands_dropped.to_i

    def rules_inactive_count = @rules_inactive.to_i

    def budget_records
      period = current_period
      budget_id = self.class.source_id("budget", period.first.iso8601)

      budget = {
        "type" => "Budget",
        "data" => {
          "id" => budget_id,
          "start_date" => period.first.iso8601,
          "end_date" => period.last.iso8601,
          "currency" => nil
        }
      }

      lines = budget_rows.filter_map do |row|
        # Named apart from the Budget record above: assigning the same local
        # inside this block would overwrite it.
        parsed = MoneyMoneyImport::Userdata.budget(decode_hex(row["userdata_hex"]))
        next if parsed.nil?
        # Only a monthly interval is confirmed against the real database; any
        # other value would silently become a monthly amount otherwise.
        next unless [ nil, 0 ].include?(parsed[:interval])

        {
          "type" => "BudgetCategory",
          "data" => {
            "id" => self.class.source_id("budget_category", row["rowid"]),
            "budget_id" => budget_id,
            "category_id" => self.class.source_id("category", row["rowid"]),
            "budgeted_spending" => format("%.2f", parsed[:amount]),
            "rollover_enabled" => false
          }
        }
      end

      return [] if lines.empty?

      [ budget ] + lines
    end

    # MoneyMoney can store a category with no name at all (rowid 1 in a real
    # database, referenced by 884 bookings). Sure rejects a blank name, so the
    # whole import would abort; it needs a name to land at all.
    def category_name(row)
      row["name"].presence || "(ohne Kategorie)"
    end

    # SQLite's hex() renders bytes as ASCII pairs, which survives CSV.
    def decode_hex(value)
      return nil if value.blank?

      [ value ].pack("H*")
    end

    # Sure budgets are calendar months, so the current one is the only period
    # MoneyMoney's single stored value can describe.
    def current_period
      today = Date.current
      today.beginning_of_month..today.end_of_month
    end

    class RuleError < StandardError; end
end
