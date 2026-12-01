class EnableBankingAccount < ApplicationRecord
  include CurrencyNormalizable, Encryptable, IgnorableProviderAccount

  # Encrypt raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    # Not deterministic: the IBAN is never looked up by value, so equal IBANs
    # need not share a ciphertext.
    encrypts :iban
  end

  # The same IBAN from the bank and from the account form compares equal.
  before_validation { self.iban = BankAccountIdentifiable.normalize(iban) }

  belongs_to :enable_banking_item

  # New association through account_providers
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :uid, presence: true, uniqueness: { scope: :enable_banking_item_id }
  # account_id is not uniquely scoped: uid already enforces one-account-per-identifier per item

  # Helper to get account using account_providers system
  def current_account
    account
  end

  # Returns the API account ID (UUID) for Enable Banking API calls
  # The Enable Banking API requires a valid UUID for balance/transaction endpoints
  # Falls back to raw_payload["uid"] for existing accounts that have the wrong account_id stored
  def api_account_id
    # Check if account_id looks like a valid UUID (not an identification_hash)
    if account_id.present? && account_id.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i)
      account_id
    else
      # Fall back to raw_payload for existing accounts with incorrect account_id
      raw_payload&.dig("uid") || account_id || uid
    end
  end

  # Map PSD2 cash_account_type codes to user-friendly names
  # Based on ISO 20022 External Cash Account Type codes
  def account_type_display
    return nil unless account_type.present?

    type_mappings = {
      "CACC" => "Current/Checking Account",
      "SVGS" => "Savings Account",
      "CARD" => "Card Account",
      "CRCD" => "Credit Card",
      "LOAN" => "Loan Account",
      "MORT" => "Mortgage Account",
      "ODFT" => "Overdraft Account",
      "CASH" => "Cash Account",
      "TRAN" => "Transacting Account",
      "SALA" => "Salary Account",
      "MOMA" => "Money Market Account",
      "NREX" => "Non-Resident External Account",
      "TAXE" => "Tax Account",
      "TRAS" => "Cash Trading Account",
      "ONDP" => "Overnight Deposit"
    }

    type_mappings[account_type.upcase] || account_type.titleize
  end

  CASH_ACCOUNT_TYPE_MAP = {
    "CACC" => { type: "Depository", subtype: "checking" },
    "SVGS" => { type: "Depository", subtype: "savings" },
    "CARD" => { type: "CreditCard", subtype: "credit_card" },
    "CRCD" => { type: "CreditCard", subtype: "credit_card" },
    "LOAN" => { type: "Loan",       subtype: nil },
    "MORT" => { type: "Loan",       subtype: "mortgage" },
    "ODFT" => { type: "Depository", subtype: "checking" },
    "TRAN" => { type: "Depository", subtype: "checking" },
    "SALA" => { type: "Depository", subtype: "checking" },
    "MOMA" => { type: "Depository", subtype: "savings" },
    "NREX" => { type: "Depository", subtype: "checking" },
    "TAXE" => { type: "Depository", subtype: "checking" },
    "TRAS" => { type: "Depository", subtype: "checking" },
    "ONDP" => { type: "Depository", subtype: "savings" },
    "CASH" => { type: "Depository", subtype: "checking" },
    "OTHR" => nil
  }.freeze

  def suggested_account_type
    CASH_ACCOUNT_TYPE_MAP[account_type&.upcase]&.dig(:type)
  end

  def suggested_subtype
    CASH_ACCOUNT_TYPE_MAP[account_type&.upcase]&.dig(:subtype)
  end

  def upsert_enable_banking_snapshot!(account_snapshot)
    snapshot = account_snapshot.with_indifferent_access

    raw_account_id = snapshot[:account_id]
    account_id_data = if raw_account_id.is_a?(Hash)
      raw_account_id
    elsif raw_account_id.is_a?(Array) && raw_account_id.first.is_a?(Hash)
      raw_account_id.find { |item| item[:iban].present? } || {}
    else
      {}
    end

    credit_limit_amount = snapshot.dig(:credit_limit, :amount)

    update!(
      current_balance: nil,
      # Preserve an established currency when the snapshot omits or mangles it
      # (normalized, so blank/invalid stored values still fall through) —
      # EUR only for records that never had a valid currency. Mirrors the
      # equivalent Lunch Flow fix; PSD2 payloads usually carry currency, so
      # this is parity/safety rather than an observed failure.
      currency: parse_currency(snapshot[:currency]) || parse_currency(currency) || "EUR",
      name: build_account_name(snapshot),
      account_id: snapshot[:uid],
      uid: snapshot[:identification_hash] || snapshot[:uid],
      iban: account_id_data[:iban] || snapshot[:iban],
      account_type: snapshot[:cash_account_type] || snapshot[:account_type],
      account_status: "active",
      provider: "enable_banking",
      product: snapshot[:product],
      credit_limit: parse_decimal_safe(credit_limit_amount),
      identification_hashes: snapshot[:identification_hashes] || [],
      institution_metadata: {
        name: enable_banking_item&.aspsp_name,
        aspsp_name: enable_banking_item&.aspsp_name,
        bic: snapshot.dig(:account_servicer, :bic_fi),
        servicer_name: snapshot.dig(:account_servicer, :name)
      }.compact,
      raw_payload: account_snapshot
    )

    propagate_account_identifier_to_account!
  end

  # Keeps the session-scoped identifiers current without storing anything else,
  # so an ignored account can still sync once the user links it.
  def refresh_session_identifiers!(account_snapshot)
    snapshot = account_snapshot.with_indifferent_access
    update!(account_id: snapshot[:uid], identification_hashes: snapshot[:identification_hashes] || identification_hashes)
  end

  def upsert_enable_banking_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  # The account's identification as ISO 20022 sends it: the IBAN, or else
  # the "other" identifier with its scheme code and issuer as sent and the
  # servicer's clearing code. Nil when the bank sent neither, or only a
  # masked identifier (a masked IBAN fails its check digits once the mask is
  # stripped).
  def bank_account_identification
    servicer = raw_snapshot_value(:account_servicer)
    bic = BankAccountIdentifiable.normalize(servicer.is_a?(Hash) ? servicer["bic_fi"] : nil) ||
      BankAccountIdentifiable.normalize(institution_metadata.to_h.with_indifferent_access[:bic])

    if BankAccountIdentifiable.valid_iban?(iban)
      return { account_identifier: iban, account_identifier_scheme: "IBAN", bank_bic: bic }.compact
    end

    other = raw_account_id_hash["other"]
    return unless other.is_a?(Hash)

    raw_identifier = other["identification"]
    raw_scheme = other["scheme_name"] if other["scheme_name"].is_a?(String)
    return unless raw_identifier.is_a?(String)
    return if BankAccountIdentifiable.masked?(raw_identifier, scheme: raw_scheme)

    identifier = BankAccountIdentifiable.normalize(raw_identifier)
    return if identifier.nil?

    scheme = BankAccountIdentifiable.normalize_scheme(raw_scheme)
    scheme = "OTHER" unless scheme&.match?(BankAccountIdentifiable::SCHEME_FORMAT)
    issuer = other["issuer"].strip.presence if other["issuer"].is_a?(String) && scheme != "IBAN"

    clearing = servicer.is_a?(Hash) ? servicer["clearing_system_member_id"] : nil
    clearing_system = clearing.is_a?(Hash) ? clearing["clearing_system_id"].to_s.upcase.presence : nil
    clearing_system = nil unless BankAccountIdentifiable::CLEARING_SYSTEMS.key?(clearing_system)
    member_id = clearing["member_id"] if clearing_system && clearing["member_id"].is_a?(String)
    member_id = BankAccountIdentifiable.normalize(member_id)
    {
      account_identifier: identifier,
      account_identifier_scheme: scheme,
      account_identifier_issuer: issuer,
      bank_bic: bic,
      bank_clearing_system: (clearing_system if member_id),
      bank_clearing_member_id: member_id
    }.compact
  end

  # Only fills a blank account identifier with the provider's, and never a
  # blank the user set deliberately (see Enrichable): a plain blank check
  # can't tell "never touched" from "cleared on purpose".
  #
  # Public: account discovery runs before the linking AccountProvider exists,
  # so this is a no-op then (current_account is nil). The controller calls it
  # again right after linking, and the importer on every sync.
  def propagate_account_identifier_to_account!
    identification = bank_account_identification
    return if identification.nil?

    target = current_account
    return if target.nil? || !target.supports_account_identifier?
    # Runs on every sync, so skip the row lock when there is nothing to fill.
    return if target.account_identifier.present? || target.locked?(:account_identifier)

    # Relinking holds this row's lock while it moves the mapping and releases
    # the identifier from the former account, so the mapping read under the
    # same lock is the current one and the former account can't be refilled.
    # #with_lock then reloads target under SELECT FOR UPDATE, so a manual edit
    # that lands after the check above is not overwritten.
    transaction do
      self.class.lock.find(id)
      target = AccountProvider.find_by(provider: self)&.account
      next if target.nil? || !target.supports_account_identifier?

      target.with_lock do
        next if target.account_identifier.present? || target.locked?(:account_identifier)

        # A plain update, not enrich_attribute: that logs the value to
        # data_enrichments, which is not encrypted. An identifier that fails
        # validation never fails the sync: when the bank code doesn't check out,
        # the identifier is kept under its own scheme without it, and anything
        # still invalid is left out.
        next if target.update(identification)

        target.restore_attributes
        if identification.key?(:bank_clearing_member_id)
          target.update(identification.except(:bank_clearing_system, :bank_clearing_member_id))
        end
      end
    end
  end

  # On relink the identifier follows the provider to the chosen account. The
  # previously linked account (deleted only after the relink commits, if at
  # all) would otherwise keep it, and two accounts with one identifier leave
  # counterparty matching ambiguous.
  def release_account_identifier_from!(previous_account)
    identification = bank_account_identification
    return if identification.nil? || !releasable_identifier?(previous_account, identification)

    # Re-checked under the row lock, so an identifier the user typed in the
    # meantime is left alone.
    released = previous_account.with_lock do
      next false unless releasable_identifier?(previous_account, identification)

      previous_account.update_columns(BankAccountIdentifiable::IDENTIFICATION_ATTRIBUTES.index_with(nil))
    end
    # update_columns skips Account's commit callback; transactions linked to
    # the previous account by this identifier must be relinked all the same.
    RematchCounterpartyAccountsJob.perform_later(previous_account.family) if released
  end

  writes_unless_ignored :upsert_enable_banking_snapshot!, :upsert_enable_banking_transactions_snapshot!

  private

    def releasable_identifier?(account, identification)
      account.same_bank_account_as?(
        scheme: identification[:account_identifier_scheme],
        identifier: identification[:account_identifier],
        issuer: identification[:account_identifier_issuer],
        clearing_system: identification[:bank_clearing_system],
        clearing_member_id: identification[:bank_clearing_member_id]
      )
    end

    def raw_snapshot_value(key)
      payload = raw_payload
      payload = payload.with_indifferent_access if payload.is_a?(Hash)
      payload.is_a?(Hash) ? payload[key] : nil
    end

    def raw_account_id_hash
      raw = raw_snapshot_value(:account_id)
      raw = raw.find { |item| item.is_a?(Hash) && item["other"].present? } || raw.first if raw.is_a?(Array)
      raw.is_a?(Hash) ? raw.with_indifferent_access : {}
    end

    def ignored_snapshot_reset
      { current_balance: nil, raw_payload: nil, raw_transactions_payload: nil }
    end

    def build_account_name(snapshot)
      # Try to build a meaningful name from the account data
      raw_account_id = snapshot[:account_id]
      account_id_data = if raw_account_id.is_a?(Hash)
        raw_account_id
      elsif raw_account_id.is_a?(Array) && raw_account_id.first.is_a?(Hash)
        raw_account_id.find { |item| item[:iban].present? } || {}
      else
        {}
      end
      iban = account_id_data[:iban] || snapshot[:iban]

      if snapshot[:name].present?
        snapshot[:name]
      elsif iban.present?
        # Use last 4 digits of IBAN for privacy
        "Account ...#{iban[-4..]}"
      else
        "Enable Banking Account"
      end
    end

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for EnableBanking account #{id}, defaulting to EUR")
    end

    def parse_decimal_safe(value)
      return nil if value.blank?
      BigDecimal(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end
end
