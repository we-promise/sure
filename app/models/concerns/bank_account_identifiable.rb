# How a bank account is identified, modelled on ISO 20022: the account itself
# is either an IBAN or another identifier with its scheme
# (AccountIdentification: IBAN | Othr/Id + SchmeNm), and the bank is a BIC
# and/or a national clearing code (FinancialInstitutionIdentification:
# BICFI, ClrSysMmbId). An IBAN already names its bank, so it carries no
# clearing code.
#
# The identifier, the BIC and the clearing code are encrypted without
# determinism: matching loads a family's few records and compares in Ruby,
# never by value in SQL. Scheme, issuer and clearing system are only codes.
#
# The scheme is kept as the bank sent it (BBAN, an ISO external code, or a
# proprietary scheme with its issuer), so matching compares like with like.
# OTHER means no scheme was given. Masked identifiers (a masked IBAN or card
# number) are refused: they can't be matched and would collide.
module BankAccountIdentifiable
  extend ActiveSupport::Concern
  include Encryptable

  # The schemes the form offers. Providers may store any other code.
  SCHEMES = %w[IBAN BBAN OTHER].freeze
  SCHEME_FORMAT = /\A[A-Z0-9]{1,35}\z/
  # Scheme codes that never name a bank account worth storing: a masked IBAN
  # or card number, a card number (PCI data) or a card issuer number, and
  # identifiers of a person or organisation (passport, tax or national id,
  # customer number and the like) that share the same ISO 20022 type.
  REFUSED_SCHEMES = %w[
    MIBN MPAN CPAN AIIN
    ARNU CCPT CHID COID CUSI CUST DRLC DUNS EMPL GS1G NIDN SOSE SREN SRET TXID
  ].freeze
  # Characters banks use to hide digits, or a run of X in place of them.
  MASK_PATTERN = /[*\u2022\u25CF\u00B7\u2026]|X{3,}/i
  MASK_CHARACTERS = /[*\u2022\u25CF\u00B7\u2026]/

  # ISO 20022 ExternalClearingSystemIdentification1Code, with the format of
  # the member id (the bank code) after normalization. OTHER takes any
  # letters and digits.
  CLEARING_SYSTEMS = {
    "USABA" => /\A\d{9}\z/,              # US routing number (ABA)
    "CACPA" => /\A\d{9}\z/,              # Canada: 0 + institution (3) + transit (5)
    "AUBSB" => /\A\d{6}\z/,              # Australia BSB
    "NZNCC" => /\A\d{6}\z/,              # New Zealand bank (2) + branch (4)
    "GBDSC" => /\A\d{6}\z/,              # UK sort code
    "INFSC" => /\A[A-Z]{4}0[A-Z0-9]{6}\z/, # India IFSC
    "ZANCC" => /\A\d{6}\z/,              # South Africa branch code
    "HKNCC" => /\A\d{3}\z/,              # Hong Kong bank code
    "JPZGN" => /\A\d{7}\z/,              # Japan Zengin: bank (4) + branch (3)
    "DEBLZ" => /\A\d{8}\z/,              # Germany Bankleitzahl
    "ATBLZ" => /\A\d{5}\z/,              # Austria Bankleitzahl
    "CHBCC" => /\A\d{3,5}\z/,            # Switzerland IID
    "OTHER" => /\A[A-Z0-9]{1,35}\z/
  }.freeze

  # The account number that goes with each clearing system's bank code
  # (BBAN), after normalization. OTHER takes any letters and digits.
  ACCOUNT_NUMBER_FORMATS = {
    "USABA" => /\A\d{4,17}\z/,
    "CACPA" => /\A\d{5,12}\z/,
    "AUBSB" => /\A\d{4,10}\z/,
    "NZNCC" => /\A\d{9,10}\z/,             # account (7) + suffix (2-3)
    "GBDSC" => /\A\d{6,10}\z/,            # 8 usually; Pay.UK lists 6, 7, 9 and 10
    "INFSC" => /\A\d{9,18}\z/,
    "ZANCC" => /\A\d{7,11}\z/,
    "HKNCC" => /\A\d{6,12}\z/,             # branch (3) + account
    "JPZGN" => /\A\d{7}\z/,
    "DEBLZ" => /\A\d{1,10}\z/,
    "ATBLZ" => /\A\d{4,11}\z/,
    "CHBCC" => /\A[A-Z0-9]{1,12}\z/,
    "OTHER" => /\A[A-Z0-9]{1,34}\z/
  }.freeze

  # The clearing system a family in this country most likely uses for a
  # domestic account number. Countries not listed use IBAN.
  CLEARING_SYSTEM_BY_COUNTRY = {
    "US" => "USABA", "CA" => "CACPA", "AU" => "AUBSB", "NZ" => "NZNCC", "GB" => "GBDSC",
    "IN" => "INFSC", "ZA" => "ZANCC", "HK" => "HKNCC", "JP" => "JPZGN"
  }.freeze

  IDENTIFICATION_ATTRIBUTES = %i[
    account_identifier account_identifier_scheme account_identifier_issuer
    bank_bic bank_clearing_system bank_clearing_member_id
  ].freeze

  BIC_FORMAT = /\A[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?\z/
  IBAN_FORMAT = /\A[A-Z]{2}\d{2}[A-Z0-9]{11,30}\z/
  # IBAN length per country from the SWIFT IBAN registry. A country not
  # listed is refused: its check digits alone would let any two letters pass.
  IBAN_LENGTHS = {
    "AD" => 24, "AE" => 23, "AL" => 28, "AT" => 20, "AZ" => 28, "BA" => 20, "BE" => 16,
    "BG" => 22, "BH" => 22, "BI" => 27, "BR" => 29, "BY" => 28, "CH" => 21, "CR" => 22,
    "CY" => 28, "CZ" => 24, "DE" => 22, "DJ" => 27, "DK" => 18, "DO" => 28, "EE" => 20,
    "EG" => 29, "ES" => 24, "FI" => 18, "FK" => 18, "FO" => 18, "FR" => 27, "GB" => 22,
    "GE" => 22, "GI" => 23, "GL" => 18, "GR" => 27, "GT" => 28, "HN" => 28, "HR" => 21,
    "HU" => 28, "IE" => 22, "IL" => 23, "IQ" => 23, "IS" => 26, "IT" => 27, "JO" => 30,
    "KW" => 30, "KZ" => 20, "LB" => 28, "LC" => 32, "LI" => 21, "LT" => 20, "LU" => 20,
    "LV" => 21, "LY" => 25, "MC" => 27, "MD" => 24, "ME" => 22, "MK" => 19, "MN" => 20,
    "MR" => 27, "MT" => 31, "MU" => 30, "NI" => 28, "NL" => 18, "NO" => 15, "OM" => 23,
    "PK" => 24, "PL" => 28, "PS" => 29, "PT" => 25, "QA" => 29, "RO" => 24, "RS" => 22,
    "RU" => 33, "SA" => 24, "SC" => 31, "SD" => 18, "SE" => 24, "SI" => 19, "SK" => 24,
    "SM" => 27, "SO" => 23, "ST" => 25, "SV" => 28, "TL" => 23, "TN" => 24, "TR" => 26,
    "UA" => 29, "VA" => 22, "VG" => 24, "XK" => 20, "YE" => 30
  }.freeze

  class << self
    # Letters and digits only, upcased, so the same identifier pasted with
    # spaces, dots or dashes compares equal.
    def normalize(value)
      value.to_s.gsub(/[^a-zA-Z0-9]/, "").upcase.presence
    end

    # The scheme code as sent, upcased; nil when none was given.
    def normalize_scheme(value)
      value.to_s.strip.upcase.presence
    end

    # True for a masked value or a refused scheme. Checked on the raw value:
    # normalizing strips the mask characters. A run of X is a mask only when
    # the value isn't a valid IBAN as it stands (XXXX can be a real bank code).
    def masked?(value, scheme: nil)
      return true if REFUSED_SCHEMES.include?(normalize_scheme(scheme))

      value = value.to_s
      return true if value.match?(MASK_CHARACTERS)
      return false unless value.match?(MASK_PATTERN)

      !valid_iban?(normalize(value))
    end

    def valid_iban?(value)
      value = value.to_s
      return false unless value.match?(IBAN_FORMAT)

      return false unless value.length == IBAN_LENGTHS[value[0, 2]]

      rearranged = value[4..] + value[0, 4]
      rearranged.gsub(/[A-Z]/) { |letter| (letter.ord - 55).to_s }.to_i % 97 == 1
    end

    # ABA routing numbers carry a weighted check digit (3, 7, 1).
    def valid_aba_routing_number?(value)
      return false unless value.to_s.match?(/\A\d{9}\z/)

      value.chars.map(&:to_i).each_slice(3).sum { |a, b, c| 3 * a + 7 * b + c } % 10 == 0
    end

    def default_clearing_system_for(country)
      CLEARING_SYSTEM_BY_COUNTRY[country.to_s.upcase]
    end
  end

  included do
    if encryption_ready?
      encrypts :account_identifier, :bank_bic, :bank_clearing_member_id
    end

    before_validation :normalize_bank_account_identification

    validates :account_identifier_scheme, format: { with: SCHEME_FORMAT }, allow_nil: true
    validates :account_identifier_scheme, exclusion: { in: REFUSED_SCHEMES }, allow_nil: true
    validates :account_identifier_issuer, length: { maximum: 35 }, allow_nil: true
    validates :bank_clearing_system, inclusion: { in: CLEARING_SYSTEMS.keys }, allow_nil: true
    validate :bank_account_identification_is_well_formed
  end

  def account_identifier_iban?
    account_identifier_scheme == "IBAN"
  end

  def account_identifier_last4
    account_identifier.to_s.last(4).presence
  end

  def clear_bank_account_identification
    IDENTIFICATION_ATTRIBUTES.each { |attribute| self[attribute] = nil }
  end

  # The same account at the same bank. Different schemes never match: an IBAN
  # and a national number are not compared. An issuer or a clearing code
  # counts only when both sides have one.
  def same_bank_account_as?(scheme:, identifier:, issuer: nil, clearing_system: nil, clearing_member_id: nil)
    return false if account_identifier.blank? || identifier.blank?
    return false unless account_identifier_scheme == scheme && account_identifier == identifier
    return false if account_identifier_issuer.present? && issuer.present? && account_identifier_issuer != issuer

    return true if bank_clearing_member_id.blank? || clearing_member_id.blank?

    bank_clearing_system == clearing_system && bank_clearing_member_id == clearing_member_id
  end

  private
    def normalize_bank_account_identification
      @account_identifier_masked = will_save_change_to_account_identifier? &&
        BankAccountIdentifiable.masked?(account_identifier)
      # A masked value stays as entered, so validating again still sees the
      # mask and it can never be saved with the mask stripped.
      self.account_identifier = BankAccountIdentifiable.normalize(account_identifier) unless @account_identifier_masked
      self.bank_bic = BankAccountIdentifiable.normalize(bank_bic)
      self.bank_clearing_member_id = BankAccountIdentifiable.normalize(bank_clearing_member_id)
      self.bank_clearing_system = bank_clearing_system.presence
      self.account_identifier_scheme = BankAccountIdentifiable.normalize_scheme(account_identifier_scheme)
      self.account_identifier_issuer = account_identifier_issuer.to_s.strip.presence

      if account_identifier.blank?
        clear_bank_account_identification
        return
      end

      self.account_identifier_scheme ||= "IBAN"
      if account_identifier_iban?
        self.account_identifier_issuer = nil
        self.bank_clearing_system = nil
        self.bank_clearing_member_id = nil
      elsif bank_clearing_member_id.blank?
        self.bank_clearing_system = nil
      end
    end

    # Each scheme has its own rules: an IBAN its check digits, an account
    # number (BBAN) with a bank code the format of that bank code system, any
    # other identifier only letters and digits.
    def bank_account_identification_is_well_formed
      return if account_identifier.blank?

      if @account_identifier_masked
        errors.add(:account_identifier, :invalid)
        return
      end

      case account_identifier_scheme
      when "IBAN"
        errors.add(:account_identifier, :invalid) unless BankAccountIdentifiable.valid_iban?(account_identifier)
      when "BBAN"
        validate_bank_account_number
      else
        errors.add(:account_identifier, :too_long, count: 34) if account_identifier.length > 34
      end

      errors.add(:bank_bic, :invalid) if bank_bic.present? && !bank_bic.match?(BIC_FORMAT)

      validate_bank_clearing_code if bank_clearing_member_id.present?
    end

    # Without a bank code there is no national format to check against.
    def validate_bank_account_number
      format = ACCOUNT_NUMBER_FORMATS[bank_clearing_system] if bank_clearing_member_id.present?
      format ||= ACCOUNT_NUMBER_FORMATS["OTHER"]
      errors.add(:account_identifier, :invalid) unless account_identifier.match?(format)
    end

    def validate_bank_clearing_code
      format = CLEARING_SYSTEMS[bank_clearing_system]
      if format.nil?
        errors.add(:bank_clearing_system, :blank)
      elsif !bank_clearing_member_id.match?(format)
        errors.add(:bank_clearing_member_id, :invalid)
      elsif bank_clearing_system == "USABA" && !BankAccountIdentifiable.valid_aba_routing_number?(bank_clearing_member_id)
        errors.add(:bank_clearing_member_id, :invalid)
      end
    end
end
