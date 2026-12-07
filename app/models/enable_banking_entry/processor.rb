require "digest/md5"

class EnableBankingEntry::Processor
  include CurrencyNormalizable
  extend CurrencyNormalizable
  include CardAuthorizationHold

  # Small-merchant card terminal providers that prefix the payee with "KEYWORD *"
  PAYMENT_PROCESSOR_PREFIX = /\A(SUMUP|SQ|IZETTLE|ZETTLE|PAYPAL)\s*\*\s*/i

  # Payment wallets that some ASPSPs prefix onto the descriptor of a card
  # purchase, e.g. "Apple pay: <payee and terminal text>". The wallet is how the
  # card was presented, not who was paid, so it is stripped before anything reads
  # the remittance text.
  #
  # Without this, a family that already knows a merchant named after the wallet
  # -- which happens after one purchase from that brand's own store, since
  # Family#known_merchant_names contains every merchant already assigned to a
  # transaction -- has every wallet-paid transaction named after the wallet and
  # assigned to it, and the real payee is never read.
  WALLET_PREFIX = /\A(?:apple|google|samsung)\s+pay\s*:\s*/i

  # Wise sends card payments without a counterparty, as two remittance lines: a
  # CARD-<digits> id, then "Card transaction of 9.34 EUR issued by <merchant>".
  # The id is skipped as a technical line and the wording before the merchant is
  # removed, so the entry is named after the merchant.
  CARD_REMITTANCE_ID = /\ACARD-\d+\z/i
  CARD_TRANSACTION_PREFIX = /\ACard transaction of\s+[\d.,]+\s+[A-Z]{3}\s+issued by\s+/i

  # Guard against spurious matches from very short known merchant names (e.g. a
  # 2-letter FamilyMerchant name matching inside unrelated text, like "IT" would
  # inside "NAME IT" -- a real chain name observed in this issue's own data).
  MIN_KNOWN_MERCHANT_MATCH_LENGTH = 3
  # A remittance line that is only a labelled reference ("Reference 0394676",
  # "Faktura nr 12345", "OCR: 4711"), which names no payee.
  REFERENCE_LINE = /\A(?:ref(?:erence|erens)?|invoice|faktura|ocr)\b\.?\s*(?:no\.?|nr\.?|number)?\s*[:#]?\s*(?=[^\s]*\d)[\w\/-]+\z/i
  # A masked card number written with spaces ("474836 XXXXXX 6879"), whose mask
  # characters would otherwise pass as letters. Kept local so card-hold
  # detection, which uses the contiguous form, is unaffected.
  SPACED_MASKED_CARD = /\A\d{4,6}\s+[x*]{4,8}\s+\d{4}\z/i

  # Prefix of the identifier synthesised for a transaction the ASPSP returned
  # with neither transaction_id nor entry_reference.
  CONTENT_ID_PREFIX = "enable_banking_content_"

  # extra key listing external_ids a transaction was previously stored under.
  #
  # Deliberately not auto_claimed_pending_ids. That key also makes
  # Account::ProviderImportAdapter#import_transaction keep the stored date and
  # ignore the incoming one, which is right for a pending row claimed by its
  # booked twin and wrong here: these are BOOK rows whose date the ASPSP may
  # still correct, and the key is never removed, so the date would freeze
  # permanently. EnableBankingAccount::Transactions::Processor reads both keys
  # into excluded_ids, which is the behaviour actually wanted.
  SUPERSEDED_IDS_KEY = "superseded_external_ids"

  # enable_banking_transaction is the raw hash fetched from Enable Banking API
  # Transaction structure from Enable Banking:
  # {
  #   transaction_id, entry_reference, booking_date, value_date, transaction_date,
  #   transaction_amount: { amount, currency },
  #   creditor_name, debtor_name, remittance_information, ...
  # }
  #
  # Deliberately excludes counterparty IBAN, unlike the importer's dedup key
  # (see EnableBankingItem::Importer#build_transaction_base_key /
  # #distinct_ibans_by_base_key). This is a known, narrower gap: two ID-less
  # transactions that share identical base content but differ only by
  # counterparty IBAN both survive dedup as distinct raw rows, but still
  # collapse onto the same external_id here and get merged into one Entry by
  # the transaction processor. Including the IBAN would close that gap, but
  # would also change the external_id of every existing content-ID-based
  # transaction on its next sync for ASPSPs that omit transaction_id/
  # entry_reference (a real, pre-existing production code path) -- each one
  # would import as a brand-new duplicate Entry instead of updating in place.
  # Accepted as a tradeoff: the collision requires an ASPSP that omits both
  # ID fields *and* two distinct payments with byte-identical date/amount/
  # currency/direction/creditor/debtor/remittance text, which is rare enough
  # to prefer stability for the common case.
  #
  # The same gap exists, for the same reason, when transaction_id/entry_reference
  # IS present but reused by the ASPSP across two genuinely distinct payments
  # (the API docs don't guarantee uniqueness -- see the importer's dedup key
  # comment): the dedup pass can now correctly keep both as separate raw rows
  # when their counterparty IBANs differ, but they still compute the SAME
  # external_id here and get collapsed into one Entry during import, silently
  # dropping one real transaction. Folding IBAN into this branch's ID would
  # have the identical every-existing-transaction-becomes-a-duplicate problem
  # as above, just triggered by a much more common ASPSP behavior (a present
  # but reused transaction_id, vs. an absent one) -- so it's deliberately
  # left as the wider, still-open half of this same accepted tradeoff rather
  # than patched narrowly here.
  def self.compute_external_id(raw_transaction_data)
    data = raw_transaction_data.with_indifferent_access
    id = data[:transaction_id].presence || data[:entry_reference].presence
    return "enable_banking_#{id}" if id

    # Some ASPSPs omit both transaction_id and entry_reference (both are optional
    # in PSD2). Generate a deterministic content-based ID so these transactions
    # can still be imported idempotently. Uses the same fields as the importer's
    # dedup key so the two strategies stay in sync.
    date = data[:booking_date].presence || data[:value_date].presence || data[:transaction_date]
    amount = data.dig(:transaction_amount, :amount).presence || data[:amount]
    currency = data.dig(:transaction_amount, :currency).presence || data[:currency]
    direction = data[:credit_debit_indicator]
    creditor = data.dig(:creditor, :name).presence || data[:creditor_name]
    debtor = data.dig(:debtor, :name).presence || data[:debtor_name]
    remittance = data[:remittance_information]
    remittance_key = remittance.is_a?(Array) ? remittance.compact.map(&:to_s).sort.join("|") : remittance.to_s

    content = [ date, amount, currency, direction, creditor, debtor, remittance_key ].map(&:to_s).join("\x1F")
    return nil if content.gsub("\x1F", "").blank?

    "#{CONTENT_ID_PREFIX}#{Digest::MD5.hexdigest(content)}"
  end

  # One external id per raw row. transaction_id is not guaranteed unique, so booked
  # rows sharing one are told apart by entry_reference: one keeps
  # enable_banking_<transaction_id> (the row with its own suffixed entry never does;
  # otherwise the best match for the entry stored under the plain id, else the first),
  # the others get enable_banking_<transaction_id>_<MD5(entry_reference)>.
  # Pending rows keep compute_external_id.
  #
  # @return [Array<String, nil>]
  def self.external_ids_for(raw_transactions, account: nil)
    rows = raw_transactions.map(&:with_indifferent_access)
    ids = rows.map { |data| compute_external_id(data) }
    ref = ->(i) { rows[i][:entry_reference].to_s }
    suffixed = ->(i) { "#{ids[i]}_#{Digest::MD5.hexdigest(ref[i])}" }
    groups = rows.each_index.select { |i| rows[i][:transaction_id].present? && !pending_payload?(rows[i]) }.group_by { |i| ids[i] }
    stored = account ? account.entries.where(source: "enable_banking", external_id: groups.flat_map { |id, is| [ id, *is.map(&suffixed) ] }).includes(:entryable).index_by(&:external_id) : {}

    groups.each do |legacy_id, indexes|
      free = indexes.reject { |i| stored.key?(suffixed[i]) }
      legacy = stored[legacy_id]
      kept = legacy&.entryable.try(:provider_entry_reference)
      # Without a stored reference, a locked currency is the owner's change, not the bank's: match on amount and date
      # only. On a tie the row not in the locked currency wins, since the owner changed the entry away from its row's.
      match_currency = kept.present? || !legacy&.locked?(:currency)
      score = ->(i) { movement_match(legacy, rows[i], account, match_currency: match_currency) }
      other_currency = ->(i) { !match_currency && movement_match(legacy, rows[i], account).zero? ? 1 : 0 }
      # Rows that already have a suffixed entry never take the plain id; if all do, nobody does (no duplicate).
      owner = free.each_with_index.max_by { |i, pos| [ score[i], other_currency[i], -pos ] }&.first
      # The plain entry stores its row's entry_reference. Without one (older entries): a sibling already has its
      # own entry, so the plain one is another row's unless its amount matches or was edited.
      owner = free.find { |i| ref[i] == kept } if kept && indexes.any? { |i| ref[i] == kept }
      # A stored reference missing from the payload (re-issued, or aged out): keep the entry only on an exact match.
      # The entry's date is not the bank's when the user locked it or a settled hold froze it: an amount match is then exact.
      own_date = legacy && (legacy.locked?(:date) || legacy.entryable.try(:extra)&.key?("auto_claimed_pending_ids"))
      owner = nil if kept && indexes.none? { |i| ref[i] == kept } && owner && score[owner] < (own_date ? 1 : 2)
      owner = nil if !kept && owner && legacy && free.size < indexes.size && score[owner].zero? && !legacy.protected_from_sync? && !legacy.locked?(:amount) && !legacy.locked?(:currency)
      indexes.each { |i| ids[i] = suffixed[i] unless owner && ref[i] == ref[owner] }
    end
    ids
  end

  # 2: same signed amount, currency and date as the entry; 1: same signed amount and currency; 0: neither.
  # match_currency: false leaves the currency out.
  # The currency a raw row is imported in, as #currency reads it.
  def self.row_currency(data, account)
    data = data.with_indifferent_access
    parse_currency(data.dig(:transaction_amount, :currency)) || parse_currency(data[:currency]) || account.currency
  end

  def self.movement_match(entry, data, account, match_currency: true)
    amount = data.dig(:transaction_amount, :amount).presence || data[:amount]
    return 0 if entry.nil? || amount.blank?

    signed = BigDecimal(amount.to_s).abs * (data[:credit_debit_indicator] == "CRDT" ? -1 : 1)
    currency = row_currency(data, account)
    return 0 unless entry.amount == signed && (!match_currency || entry.currency == currency)

    entry.date == transaction_date(data, account.family&.timezone) ? 2 : 1
  rescue ArgumentError, TypeError
    0
  end

  # True when the ASPSP supplied no identifier of its own, so compute_external_id
  # falls back to hashing the content.
  #
  # Read from the raw fields rather than from the synthesised id's prefix: an
  # ASPSP identifier may itself begin with "content_", which would make a real
  # identifier look synthesised and skip the claim below.
  #
  # @return [Boolean]
  def self.identifierless?(raw_transaction_data)
    data = raw_transaction_data.with_indifferent_access
    data[:transaction_id].blank? && data[:entry_reference].blank?
  end

  # External id of the movement's identifierless copy: its content hash, which
  # a later identified row claims as its predecessor.
  #
  # @return [String, nil]
  def self.content_external_id(raw_transaction_data)
    compute_external_id(raw_transaction_data.with_indifferent_access.except(:transaction_id, :entry_reference))
  end

  # PSD2/Enable Banking exposes the counterparty's own account/bank details
  # on creditor_account/creditor_agent (who we paid) or
  # debtor_account/debtor_agent (who paid us), depending on direction.
  # Populated for SEPA transfers/direct debits; typically blank for card
  # and wallet payments (those aren't account-to-account), so callers must
  # treat a blank result as "no data available", not an error.
  def self.counterparty_account_info(raw_transaction_data)
    data = raw_transaction_data.with_indifferent_access
    if data[:credit_debit_indicator] == "CRDT"
      account_key, agent_key, additional_key = :debtor_account, :debtor_agent, :debtor_account_additional_identification
    else
      account_key, agent_key, additional_key = :creditor_account, :creditor_agent, :creditor_account_additional_identification
    end

    agent = data[agent_key]
    {
      account: counterparty_identification(data[account_key], agent, data[additional_key]),
      bank_name: (agent[:name].presence if agent.is_a?(Hash) && agent[:name].is_a?(String))
    }
  end

  # The counterparty's account as ISO 20022 sends it (AccountIdentification
  # plus the agent's clearing code), with its scheme: the IBAN, else the
  # "other" identifier, else the first additional identification (sent as a
  # list, or as one object by some ASPSPs); one labelled IBAN counts as the
  # IBAN. A BBAN without a usable bank code
  # is kept as OTHER, the way Account stores it. Only string values count.
  # Nil when the bank sent none.
  def self.counterparty_identification(account, agent, additional)
    account = account.is_a?(Hash) ? account.with_indifferent_access : {}
    agent = agent.is_a?(Hash) ? agent.with_indifferent_access : {}

    # A masked IBAN fails its check digits once the mask is stripped.
    iban = identification_string(account[:iban])
    return { scheme: "IBAN", identifier: iban } if BankAccountIdentifiable.valid_iban?(iban)

    candidates = [ account[:other], *Array.wrap(additional) ].select { |value| value.is_a?(Hash) }.map(&:with_indifferent_access)
    # An "other" entry labelled IBAN is taken as the IBAN when it passes the
    # IBAN check (as EnableBankingAccount does for the account's own), and
    # skipped otherwise, so a usable identifier after it is still taken.
    other = candidates.find do |value|
      scheme = value[:scheme_name] if value[:scheme_name].is_a?(String)
      next false unless value[:identification].is_a?(String)
      next BankAccountIdentifiable.valid_iban?(identification_string(value[:identification])) if BankAccountIdentifiable.normalize_scheme(scheme) == "IBAN"

      !BankAccountIdentifiable.masked?(value[:identification], scheme: scheme) && identification_string(value[:identification])
    end
    return if other.nil?

    if other[:scheme_name].is_a?(String) && BankAccountIdentifiable.normalize_scheme(other[:scheme_name]) == "IBAN"
      return { scheme: "IBAN", identifier: identification_string(other[:identification]) }
    end

    scheme = BankAccountIdentifiable.normalize_scheme(other[:scheme_name]) if other[:scheme_name].is_a?(String)
    scheme = "OTHER" unless scheme&.match?(BankAccountIdentifiable::SCHEME_FORMAT)

    clearing = agent[:clearing_system_member_id].is_a?(Hash) ? agent[:clearing_system_member_id].with_indifferent_access : {}
    clearing_system = clearing[:clearing_system_id].to_s.upcase.presence if clearing[:clearing_system_id].is_a?(String)
    clearing_system = nil unless BankAccountIdentifiable::CLEARING_SYSTEMS.key?(clearing_system)
    clearing_member_id = identification_string(clearing[:member_id]) if clearing_system

    {
      scheme: scheme,
      identifier: identification_string(other[:identification]),
      issuer: (other[:issuer].strip.presence if other[:issuer].is_a?(String)),
      clearing_system: (clearing_system if clearing_member_id),
      clearing_member_id: clearing_member_id
    }.compact
  end

  def self.identification_string(value)
    BankAccountIdentifiable.normalize(value) if value.is_a?(String)
  end
  private_class_method :identification_string

  def self.party_name(data, key)
    value = data[key]
    nested = value.is_a?(Hash) ? value[:name] : (value if value.is_a?(String))
    nested.presence || data[:"#{key}_name"].presence
  end

  # True when a single remittance line is a technical terminal/POS booking line
  # rather than a merchant or transaction descriptor.
  #
  # Terminal booking line, e.g. "POS   45,13 AT  D6   31.07. 10:27": require the
  # keyword+amount prefix AND the trailing date+time stamp TOGETHER, not either
  # alone. Either signal in isolation false-positives on legitimate descriptors:
  # a line like "POS 45,13 BILLA DANKT ..." (merchant appended after the amount,
  # no separate technical-only element) would wrongly match on the prefix alone,
  # and a line like "Invoice paid 31.07. 10:27" would wrongly match on the date
  # suffix alone. Requiring both matches every real technical line observed in
  # production while leaving both of those legitimate shapes untouched. Day/month
  # accept 1-2 digits (not just 2) so an un-padded ASPSP date ("1.07." instead of
  # "01.07.") is still recognized as technical.
  def self.technical_remittance_line?(value)
    line = value.to_s.strip
    line.match?(CARD_REMITTANCE_ID) ||
      line.match?(/\A(POS|ATM)\s+\d+[.,]\d{2}\b.*\d{1,2}[.\/]\d{1,2}\.?\s+\d{2}:\d{2}\z/i)
  end

  # Prefer booking_date, fall back to value_date, then transaction_date.
  # Timestamps are read in the family's timezone.
  def self.transaction_date(raw_transaction_data, timezone)
    data = raw_transaction_data.with_indifferent_access
    date_value = data[:booking_date] || data[:value_date] || data[:transaction_date]

    case date_value
    when String
      if date_value.include?("T") || date_value.include?(":")
        Time.parse(date_value).in_time_zone(timezone).to_date
      else
        Date.parse(date_value)
      end
    when Integer, Float
      Time.at(date_value).in_time_zone(timezone).to_date
    when Time, DateTime
      date_value.in_time_zone(timezone).to_date
    when Date
      date_value
    else
      Rails.logger.error("Enable Banking transaction has invalid date value: #{date_value.inspect}")
      raise ArgumentError, "Invalid date format: #{date_value.inspect}"
    end
  end

  # True when the transaction represents an unfinalized card authorization hold
  # (missing provider identifiers, no legitimate counterparty name, and a masked
  # card descriptor in remittance or transaction code).
  # Certain institutions expose un-finalized card holds this way even under a "BOOK" status payload.
  #
  # @return [Boolean]
  def self.unidentified_hold?(raw_transaction_data)
    data = raw_transaction_data.with_indifferent_access
    return false unless identifierless?(data)
    return false if party_name(data, :creditor).present?

    if data[:credit_debit_indicator] == "CRDT"
      return false if party_name(data, :debtor).present?
    end

    masked_card_descriptor?(data)
  end

  # True when the transaction's remittance information or bank transaction code
  # consists of a masked card descriptor.
  #
  # When remittance information is present, requires any descriptive (non-technical)
  # lines to match MASKED_CARD_DESCRIPTOR and prevents firing if a legitimate
  # payee or merchant descriptor is present alongside a masked card PAN.
  #
  # @return [Boolean]
  def self.masked_card_descriptor?(raw_transaction_data)
    data = raw_transaction_data.with_indifferent_access
    remittance = data[:remittance_information]

    if remittance.present?
      lines = Array.wrap(remittance)
        .map { |line| line.to_s.strip.sub(WALLET_PREFIX, "").strip }
        .reject(&:blank?)

      descriptive_lines = lines.reject { |line| technical_remittance_line?(line) }

      if descriptive_lines.any?
        return descriptive_lines.all? { |line| masked_card_text?(line) }
      end
    end

    masked_card_text?(data.dig(:bank_transaction_code, :description))
  end

  # True when the ASPSP has flagged this raw payload as not yet settled, or when
  # the payload represents an unidentified card hold.
  #
  # Named pending_payload? rather than the bare pending? that Transaction#pending?
  # already uses, on purpose: this checks the incoming provider hash, not a
  # persisted row, and the two are easy to conflate at a glance.
  #
  # @return [Boolean]
  def self.pending_payload?(raw_transaction_data)
    data = raw_transaction_data.with_indifferent_access
    data[:_pending] == true || unidentified_hold?(data)
  end

  # External id of the stored pending entry this payload settles, when the ASPSP
  # identifies it: the payload's own external_id, or its entry_reference when a
  # transaction_id assigned at booking changed the external_id.
  #
  # @param pending_external_ids [Set<String>] stored pending entries still open
  # @param external_id [String, nil] the row's id from external_ids_for, when it
  #   differs from compute_external_id because rows share a transaction_id
  # @return [String, nil]
  def self.settled_pending_external_id(raw_transaction_data, pending_external_ids, external_id: nil)
    return if pending_external_ids.blank?

    data = raw_transaction_data.with_indifferent_access
    return if pending_payload?(data)

    reference = data[:entry_reference].presence
    candidates = [ external_id || compute_external_id(data), ("enable_banking_#{reference}" if reference) ]
    candidates.compact.find { |id| pending_external_ids.include?(id) }
  end

  # External ids of the rows stored under a synthesised content hash, which are
  # the only rows a later identifier can claim.
  #
  # Far smaller than the account's history: these are only the transactions the
  # ASPSP has not yet given an identifier to, which it typically does within a
  # day.
  #
  # Excludes pending rows deliberately: a pending row settling into a booked one
  # is Enable Banking's own pending->booked reconciliation's job
  # (Account::ProviderImportAdapter's pending_match), which matches and protects
  # that transition more conservatively than this claim mechanism does. Without
  # this exclusion a pending, identifierless row could be claimed here instead,
  # by a payload that has nothing to do with it settling.
  #
  # @return [Set<String>]
  def self.identifierless_external_ids_for(account)
    return Set.new if account.blank?

    prefix = ActiveRecord::Base.sanitize_sql_like(CONTENT_ID_PREFIX)
    Transaction.excluding_pending
               .joins(:entry)
               .where(entries: { account_id: account.id, source: "enable_banking" })
               .where("entries.external_id LIKE ?", "#{prefix}%")
               .pluck("entries.external_id")
               .compact
               .to_set
  end

  # known_merchant_names: optional pre-fetched Family#known_merchant_names, so a
  # caller processing many transactions in one batch (see
  # EnableBankingAccount::Transactions::Processor) can compute it once instead of
  # once per row -- same pattern as the shared import_adapter. Falls back to
  # fetching it lazily per-instance when not provided (e.g. in isolation/tests).
  #
  # identifierless_external_ids / excluded_external_ids / pending_external_ids:
  # the batch's live sets, same pattern again. All are mutated as claims happen,
  # so a row later in the same batch sees what earlier rows did -- excluded_ids
  # in the batch processor is built once, before the loop, and would otherwise
  # be stale.
  #
  # external_id: this row's id from external_ids_for over the whole payload,
  # which can differ from compute_external_id when rows share a transaction_id.
  def initialize(enable_banking_transaction, enable_banking_account:, import_adapter: nil, known_merchant_names: nil,
                 identifierless_external_ids: nil, excluded_external_ids: nil, external_id: nil, pending_external_ids: nil)
    @enable_banking_transaction = enable_banking_transaction
    @external_id = external_id
    @enable_banking_account = enable_banking_account
    @import_adapter = import_adapter
    @known_merchant_names = known_merchant_names
    @identifierless_external_ids = identifierless_external_ids
    @excluded_external_ids = excluded_external_ids
    @pending_external_ids = pending_external_ids
  end

  def process
    # Cache a safe diagnostic id upfront — used in all logging paths so rescue
    # blocks never call the potentially-raising private external_id method.
    safe_id = @external_id || self.class.compute_external_id(@enable_banking_transaction) || "unknown"

    unless account.present?
      Rails.logger.warn "EnableBankingEntry::Processor - No linked account for enable_banking_account #{enable_banking_account.id}, skipping transaction #{safe_id}"
      return nil
    end

    claim_identifierless_predecessor!
    skips = import_adapter.skipped_entries.size

    # EnableBankingAccount::Transactions::Processor re-processes the whole stored
    # payload on every sync, so a live hold passes through here once per sync until
    # it settles. Only the first import is worth a diagnostic. Evaluated before the
    # import, which is what creates the row. A hold is always identifierless with a
    # masked descriptor, so safe_id is its real content-hash id, never "unknown".
    first_hold_import = unidentified_hold? &&
      !account.entries.exists?(source: "enable_banking", external_id: safe_id)

    settled_pending_id = self.class.settled_pending_external_id(data, pending_external_ids, external_id: @external_id)

    entry = begin
      import_adapter.import_transaction(
        external_id: external_id,
        amount: amount,
        currency: currency,
        date: date,
        name: name,
        source: "enable_banking",
        merchant: merchant,
        allow_heuristic_matching: !plain_sibling_pending_match?,
        notes: notes,
        extra: extra,
        investment_activity_label: investment_activity_label,
        # Claims that exact pending entry before the adapter falls back to
        # matching any pending entry of the same amount.
        pending_transaction_id: (settled_pending_id unless settled_pending_id == external_id)
      )
    rescue ArgumentError => e
      Rails.logger.error "EnableBankingEntry::Processor - Validation error for transaction #{safe_id}: #{e.message}"
      raise
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved => e
      Rails.logger.error "EnableBankingEntry::Processor - Failed to save transaction #{safe_id}: #{e.message}"
      raise StandardError.new("Failed to import transaction: #{e.message}")
    rescue => e
      Rails.logger.error "EnableBankingEntry::Processor - Unexpected error processing transaction #{safe_id}: #{e.class} - #{e.message}"
      Rails.logger.error e.backtrace.join("\n")
      raise StandardError.new("Unexpected error importing transaction: #{e.message}")
    end

    store_entry_reference(entry) if import_adapter.skipped_entries.size == skips
    capture_unidentified_hold_diagnostic(entry, external_id: safe_id) if first_hold_import && entry
    pending_external_ids.delete(settled_pending_id) if entry && settled_pending_id

    entry
  end

  private

    attr_reader :enable_banking_transaction, :enable_banking_account

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      @account ||= enable_banking_account.current_account
    end

    def data
      @data ||= enable_banking_transaction.with_indifferent_access
    end

    def external_id
      id = @external_id || self.class.compute_external_id(data)
      raise ArgumentError, "Enable Banking transaction missing required identifier (transaction_id, entry_reference, or identifiable content)" unless id
      id
    end

    # A suffixed row must not claim, through the adapter's exact-amount pending match, the
    # pending entry still under its plain id. That entry belongs to the row keeping the plain
    # id, and stays pending when that row skips it as protected (excluded or import-locked).
    def plain_sibling_pending_match?
      plain_id = self.class.compute_external_id(data)
      return false if @external_id.nil? || @external_id == plain_id

      plain = account.entries.find_by(source: "enable_banking", external_id: plain_id)
      # The adapter tries a scheduled or manual duplicate before the pending match; keep those.
      plain&.entryable.try(:pending?) &&
        !import_adapter.find_scheduled_transaction(date: date, amount: amount, currency: currency) &&
        !import_adapter.find_duplicate_transaction(date: date, amount: amount, currency: currency) &&
        import_adapter.find_pending_transaction(date: date, amount: amount, currency: currency, source: "enable_banking") == plain
    end

    # external_ids_for reads the stored entry_reference to tell rows sharing a transaction_id
    # apart. It has its own column, so it is not part of the details rules match on. An entry
    # the adapter skipped as protected keeps what it had, as it keeps the rest of its data.
    def store_entry_reference(entry)
      reference = data[:entry_reference].to_s
      return if reference.blank? || data[:transaction_id].blank? || pending_payload? || !entry&.entryable.is_a?(Transaction)

      entry.transaction.update_column(:provider_entry_reference, reference) unless entry.transaction.provider_entry_reference == reference
    end

    def name
      return HOLD_TRANSACTION_NAME if unidentified_hold?

      # Build name from available Enable Banking transaction fields
      # Priority: counterparty name > descriptive remittance (combined with the
      # bank_transaction_code description) > bank_transaction_code description >
      # any remittance_information

      counterparty = counterparty_name
      return counterparty if counterparty.present? && !technical_card_counterparty?(counterparty)

      # Some institutions (e.g. Wise) use technical CARD-* identifiers as counterparties
      # Prefer remittance_information first in that case since it contains the real merchant label for Wise
      if technical_card_counterparty?(counterparty)
        remittance = primary_remittance_information
        return remittance.truncate(100) if remittance.present?
      end

      # The bank_transaction_code description is the transaction *type* (SEB sends
      # "Card purchase", "Direct debit", "Payment" with no counterparty), so the
      # payee is only in the remittance. Combine the two, as the other providers
      # do, so rows of different types to the same payee keep distinct names.
      bank_tx_description = data.dig(:bank_transaction_code, :description).presence
      payee = descriptive_remittance_name
      if payee
        payee = payee.truncate(100)
        return payee if bank_tx_description.nil? || payee.casecmp?(bank_tx_description)

        @combined_name = true
        return "#{payee} - #{bank_tx_description}"
      end

      # Fall back to bank_transaction_code description
      return bank_tx_description if bank_tx_description

      # Fall back to remittance_information
      remittance = primary_remittance_information
      return remittance.truncate(100) if remittance.present?

      # Final fallback: use transaction type indicator
      credit_debit_indicator == "CRDT" ? "Incoming Transfer" : "Outgoing Transfer"
    end

    def merchant
      return nil if unidentified_hold?

      # Use the counterparty when it is human readable; otherwise fall back to remittance
      # for CARD-* transactions where the remittance often contains the actual merchant
      # Without a name only a family merchant with this account number can
      # match; no shared merchant is created.
      merchant_name = merchant_name_candidate
      merchant_id = Digest::MD5.hexdigest(merchant_name.downcase) if merchant_name.present?

      @merchant ||= begin
        import_adapter.find_or_create_merchant(
          provider_merchant_id: ("enable_banking_merchant_#{merchant_id}" if merchant_id),
          name: merchant_name,
          source: "enable_banking",
          identification: counterparty_account_info[:account]
        )
      rescue ActiveRecord::RecordInvalid => e
        Rails.logger.error "EnableBankingEntry::Processor - Failed to create merchant '#{merchant_name}': #{e.message}"
        nil
      end
    end

    # The adapter detects an investment account's activity label ("Dividend",
    # "Interest", "Fee") from the start of the name. A combined
    # "payee - description" name starts with the payee instead, so the label is
    # detected from the bank description, and "" stops the adapter from reading
    # one out of a payee such as "Dividend Growth Fund". nil leaves the adapter's
    # name-based detection in place for every other name.
    def investment_activity_label
      return unless account.investment?

      label = import_adapter.detect_activity_label(data.dig(:bank_transaction_code, :description), amount)
      return label if label

      "" if combined_name?
    end

    # True when #name is "payee - description", which #name records as it
    # builds it.
    def combined_name?
      name
      @combined_name == true
    end

    def notes
      parts = []

      remittance = data[:remittance_information]
      if remittance.is_a?(Array) && remittance.any?
        parts << remittance.join("\n")
      elsif remittance.is_a?(String) && remittance.present?
        parts << remittance
      end

      parts << data[:note] if data[:note].present?

      bank_name = counterparty_account_info[:bank_name]
      if bank_name.present?
        # Stored in the entry's notes, so use the family's locale rather than
        # whatever locale the sync job happens to run under.
        note_locale = account&.family&.locale.presence || I18n.default_locale
        parts << I18n.with_locale(note_locale) { I18n.t("enable_banking_items.entry.bank_note", name: bank_name) }
      end

      parts.join("\n\n").presence
    end

    def extra
      eb = {}

      if data[:exchange_rate].present?
        eb[:fx_rate]              = data.dig(:exchange_rate, :exchange_rate)
        eb[:fx_unit_currency]     = data.dig(:exchange_rate, :unit_currency)
        eb[:fx_instructed_amount] = data.dig(:exchange_rate, :instructed_amount, :amount)
      end

      eb[:merchant_category_code] = data[:merchant_category_code] if data[:merchant_category_code].present?
      eb[:pending] = true if pending_payload?

      eb.compact!

      result = eb.empty? ? {} : { enable_banking: eb }

      # Top-level, not namespaced under enable_banking: who the transaction was
      # with is a provider-neutral fact. This key never reaches the jsonb
      # column: Account::ProviderImportAdapter#import_transaction pops it and
      # keeps only the scheme and the last four characters, plus a link when
      # the account is one of the family's own. Always sent, even as nil; a
      # nil value never clears what an earlier sync captured, because some
      # ASPSPs drop the account data on the booked re-delivery of a pending
      # transaction.
      result[:counterparty_account] = counterparty_account_info[:account]

      result.presence
    end

    def counterparty_account_info
      @counterparty_account_info ||= self.class.counterparty_account_info(data)
    end

    def amount_value
      @amount_value ||= begin
        tx_amount = data[:transaction_amount] || {}
        raw_amount = tx_amount[:amount] || data[:amount] || "0"

        absolute_amount = case raw_amount
        when String
          BigDecimal(raw_amount).abs
        when Numeric
          BigDecimal(raw_amount.to_s).abs
        else
          BigDecimal("0")
        end

        # Sure convention: positive = outflow (expense/debit from account), negative = inflow (income/credit)
        # Enable Banking: DBIT = debit from account (outflow), CRDT = credit to account (inflow)
        # Therefore: DBIT → +absolute_amount, CRDT → -absolute_amount
        #
        # For unidentified card authorization holds, the ASPSP
        # erroneously returns credit_debit_indicator: "CRDT" for an authorization hold on an outflow.
        # Force these holds to positive (outflow/expense in Sure) so they appear as pending expenses
        # and match the settled expense when it arrives.
        if unidentified_hold?
          absolute_amount
        elsif credit_debit_indicator == "CRDT"
          -absolute_amount
        else
          absolute_amount
        end
      rescue ArgumentError => e
        Rails.logger.error "Failed to parse Enable Banking transaction amount: #{raw_amount.inspect} - #{e.message}"
        raise
      end
    end

    def credit_debit_indicator
      data[:credit_debit_indicator]
    end

    def counterparty_name
      # Determine counterparty based on transaction direction
      # For outgoing payments (DBIT), counterparty is the creditor (who we paid)
      # For incoming payments (CRDT), counterparty is the debtor (who paid us)
      if credit_debit_indicator == "CRDT"
        data.dig(:debtor, :name).presence || data[:debtor_name].presence
      else
        data.dig(:creditor, :name).presence || data[:creditor_name].presence
      end
    end

    def technical_card_counterparty?(value)
      # Some providers expose card transactions with CARD-<digits> placeholders instead of a real counterparty name
      value.to_s.strip.match?(/\ACARD-\d+\z/i)
    end

    def primary_remittance_information
      lines = remittance_information_lines
      descriptive = lines.find { |line| !technical_remittance_line?(line) } || lines.first
      return descriptive if descriptive.blank?

      cleaned = strip_payment_processor_prefix(descriptive)
      # Keep a holder-only remittance whole, so a known merchant matching part
      # of the name ("Jane" in "Jane Doe") is not picked out of it.
      return cleaned if account_holder_name?(cleaned)

      matched_known_merchant_name(descriptive) || cleaned
    end

    # The remittance lines describing who was paid, one per element, with any
    # payment-wallet prefix and Wise's card-transaction wording removed and blank
    # lines dropped.
    #
    # Stripping WALLET_PREFIX here rather than at each call site keeps every
    # consumer -- the known-merchant match, the merchant candidate and the entry
    # name -- looking at the payee instead of the wallet. #notes deliberately
    # reads data[:remittance_information] directly, so the wallet used to pay is
    # still recorded on the transaction.
    #
    # @return [Array<String>] non-blank remittance lines, wallet prefix and card wording removed
    def remittance_information_lines
      remittance = data[:remittance_information]
      Array.wrap(remittance)
        .map { |value| value.to_s.strip.sub(WALLET_PREFIX, "").strip.sub(CARD_TRANSACTION_PREFIX, "").strip.presence }
        .compact
    end

    def technical_remittance_line?(value)
      self.class.technical_remittance_line?(value)
    end

    # The first remittance line that names the payee, cleaned and matched to a
    # known merchant the same way as primary_remittance_information.
    # A known merchant is trusted before the letter-count heuristic, so short
    # names such as "H&M" are kept.
    def descriptive_remittance_name
      remittance_information_lines.each do |value|
        line = strip_payment_processor_prefix(value)
        next if technical_remittance_line?(line) || masked_card_text?(line) || account_holder_name?(line)

        known_merchant = matched_known_merchant_name(line)
        return known_merchant if known_merchant
        return line if descriptive_remittance?(line)
      end

      nil
    end

    # Remittance text that reads as a name rather than a reference such as
    # "52220151204 092408560500" (fewer than three letters) or "Reference
    # 0394676", or a spaced masked card number. Technical lines, contiguous
    # masked card numbers and the account holder are already skipped by
    # descriptive_remittance_name.
    def descriptive_remittance?(value)
      !value.match?(REFERENCE_LINE) &&
        !value.match?(SPACED_MASKED_CARD) &&
        value.scan(/\p{L}/).size >= 3
    end

    def strip_payment_processor_prefix(value)
      return value if value.blank?
      value.sub(PAYMENT_PROCESSOR_PREFIX, "").strip.presence || value
    end

    # Prefer a merchant name the family already knows over any text heuristic: it's
    # already clean/trusted, and sidesteps guessing which parts of a POS line are
    # noise (store numbers, city, loyalty markers, ...) vs. part of the name.
    # Case-insensitive, whole-word match; the *stored* name (and its casing) wins,
    # so e.g. "BILLA DANKT 0007114" resolves to "Billa", not "BILLA". Longest match
    # wins when multiple known names match (prefer the more specific one).
    def matched_known_merchant_name(line)
      candidates = known_merchant_names.select do |name|
        name.length >= MIN_KNOWN_MERCHANT_MATCH_LENGTH && !account_holder_name?(name)
      end
      # Lookaround instead of \b at both ends: \b only fires on a word/non-word
      # transition, so it silently fails to match right after a name that itself
      # ends in punctuation (e.g. "A+B (Café)" ends in ")" -- a non-word char next
      # to another non-word char has no \b between them). Asserting "the boundary
      # character, if any, isn't alphanumeric" works regardless of how the known
      # name itself starts/ends.
      matches = candidates.select do |name|
        line.match?(/(?<![[:alnum:]_])#{Regexp.escape(name)}(?![[:alnum:]_])/i)
      end
      matches.max_by(&:length)
    end

    def known_merchant_names
      @known_merchant_names ||= account&.family&.known_merchant_names || []
    end

    # Some banks end a card payment's remittance with the cardholder's name, and
    # a transfer between the holder's own accounts can make that name a known
    # merchant. The holder is never the payee, so their name is not matched.
    def account_holder_name?(name)
      account_holder_names.any? { |holder| holder.casecmp?(name) }
    end

    # The account holder as Enable Banking names the account, plus this
    # transaction's own side: the debtor of a payment, the creditor of a credit.
    def account_holder_names
      @account_holder_names ||= begin
        payload = enable_banking_account.raw_payload
        own_side = credit_debit_indicator == "CRDT" ? :creditor : :debtor

        [
          payload.is_a?(Hash) ? (payload["name"] || payload[:name]) : nil,
          self.class.party_name(data, own_side),
          data[:"#{own_side}_name"]
        ].filter_map { |value| value.to_s.strip.presence }
      end
    end

    def identifierless_external_ids
      @identifierless_external_ids ||= self.class.identifierless_external_ids_for(account)
    end

    def excluded_external_ids
      @excluded_external_ids ||= Set.new
    end

    def pending_external_ids
      @pending_external_ids ||= Set.new
    end

    # Re-key the row this movement was already imported under, when the ASPSP has
    # since given it an identifier.
    #
    # Some ASPSPs return a transaction with neither transaction_id nor
    # entry_reference on the day it happens and assign one once the statement
    # closes. compute_external_id prefers the identifier and falls back to a
    # content hash, so the same movement arrives under a second identity, does not
    # match existing_ids, and imports again.
    #
    # Re-keying rather than skipping means import_transaction upserts onto the row
    # that is already there, so its category, merchant and any transfer link
    # survive.
    #
    # @return [void]
    def claim_identifierless_predecessor!
      return if account.blank?
      return if self.class.identifierless?(data)
      # A pending row can carry a real transaction_id/entry_reference (unlike a
      # BOOK row without one, which is the case this method exists for) and
      # Enable Banking's own pending->booked reconciliation in
      # Account::ProviderImportAdapter already matches and protects that
      # transition more conservatively. Keeping this claim scoped to BOOK on both
      # sides avoids the two mechanisms fighting over the same row.
      return if pending_payload?

      incoming = @external_id || self.class.compute_external_id(data)
      return if incoming.blank?

      content_id = self.class.content_external_id(data)
      return if content_id.blank? || !identifierless_external_ids.include?(content_id)

      # Already stored under its own identifier: nothing to claim, and re-keying
      # would collide with it. This also keeps two genuinely identical charges
      # apart within this mechanism -- the second finds the predecessor already
      # taken and imports as its own row. (Such charges only get this far when
      # they differ in transaction_id: EnableBankingItem::Importer's content-level
      # dedup collapses them otherwise, see #2720.) Only reached once a
      # predecessor has been found, so it costs a query per claim rather than one
      # per transaction.
      return if account.entries.exists?(source: "enable_banking", external_id: incoming)

      predecessor = account.entries.find_by(source: "enable_banking", external_id: content_id)
      return if predecessor.nil?

      # Both writes or neither. A re-key whose superseded record was lost would
      # leave the next sync free to reimport the identifierless payload row as a
      # fresh duplicate, which is the bug this method exists to prevent.
      #
      # The row is locked and re-read inside the transaction because the
      # predecessor was found outside it: EnableBankingItem::Syncer#perform_sync
      # processes transactions before scheduling account syncs, so two overlapping
      # item syncs can reach the same row. Re-checking external_id under the lock
      # means the second one steps aside instead of overwriting the identifier the
      # first just assigned.
      claimed = false
      ActiveRecord::Base.transaction do
        predecessor.lock!
        next unless predecessor.external_id == content_id

        predecessor.update_column(:external_id, incoming)
        record_superseded_identifier!(predecessor, content_id)
        claimed = true
      end
      return unless claimed

      identifierless_external_ids.delete(content_id)
      excluded_external_ids.add(content_id)
    end

    # Record the identifier a row no longer answers to.
    #
    # The stored raw payload is never pruned and every sync re-walks all of it, so
    # without this the identifierless row would find nothing under its content
    # hash and insert a duplicate on the next run.
    #
    # @return [void]
    def record_superseded_identifier!(entry, abandoned_id)
      transaction = entry.entryable
      return unless transaction.is_a?(Transaction)

      extra = transaction.extra.presence || {}
      recorded = Array(extra[SUPERSEDED_IDS_KEY])
      return if recorded.include?(abandoned_id)

      transaction.update_column(:extra, extra.merge(SUPERSEDED_IDS_KEY => recorded + [ abandoned_id ]))
    end

    def merchant_name_candidate
      counterparty = counterparty_name.to_s.strip
      return counterparty if counterparty.present? && !technical_card_counterparty?(counterparty)

      remittance = primary_remittance_information
      return nil if remittance.blank?
      # The remittance may be nothing but the holder's name, which never names the payee.
      return nil if account_holder_name?(remittance)

      # Trust remittance-derived text as a merchant candidate when either the
      # counterparty was a technical CARD-* placeholder (existing Wise case), or
      # the text matched an ALREADY-KNOWN merchant for this family. Inventing a
      # brand-new merchant from raw noisy POS text (blank counterparty, no CARD-*
      # signal, no known-merchant match) stays out of scope, unchanged from #2935.
      return remittance.truncate(100, omission: "") if technical_card_counterparty?(counterparty)
      return remittance if known_merchant_names.include?(remittance)

      nil
    end

    def amount
      # Sure convention: positive = outflow (debit/expense), negative = inflow (credit/income)
      # amount_value already applies this: DBIT → +absolute, CRDT → -absolute
      amount_value
    end

    def currency
      tx_amount = data[:transaction_amount] || {}
      parse_currency(tx_amount[:currency]) || parse_currency(data[:currency]) || account&.currency || "EUR"
    end

    def log_invalid_currency(currency_value)
      safe_id = self.class.compute_external_id(data) || "unknown"
      Rails.logger.warn("Invalid currency code '#{currency_value}' in Enable Banking transaction #{safe_id}, falling back to account currency")
    end

    def date
      self.class.transaction_date(data, account&.family&.timezone)
    rescue ArgumentError, TypeError => e
      date_value = data[:booking_date] || data[:value_date] || data[:transaction_date]
      Rails.logger.error("Failed to parse Enable Banking transaction date '#{date_value}': #{e.message}")
      raise ArgumentError, "Unable to parse transaction date: #{date_value.inspect}"
    end

    def pending_payload?
      data[:_pending] == true || unidentified_hold?
    end

    # Called only after a successful first import of a hold. Every argument was
    # already evaluated by that import, so nothing here can raise before
    # DebugLogEntry.capture's own rescue takes over.
    #
    # Enable Banking amounts are absolute and the direction is carried by
    # credit_debit_indicator, so the sign was inverted exactly when the hold
    # arrived as CRDT. A DBIT hold is still normalized (name, merchant, pending)
    # but keeps its sign.
    def capture_unidentified_hold_diagnostic(entry, external_id:)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: HOLD_DIAGNOSTIC_MESSAGE,
        source: self.class.name,
        provider_key: "enable_banking",
        family: account.family,
        account: account,
        account_provider: enable_banking_account.account_provider,
        metadata: {
          external_id: external_id,
          entry_id: entry.id,
          raw_amount: (data.dig(:transaction_amount, :amount) || data[:amount]).to_s,
          credit_debit_indicator: credit_debit_indicator,
          sign_inverted: credit_debit_indicator == "CRDT",
          amount: amount.to_s,
          currency: currency
        }
      )
    end
end
