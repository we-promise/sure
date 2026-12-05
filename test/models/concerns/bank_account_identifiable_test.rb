require "test_helper"

class BankAccountIdentifiableTest < ActiveSupport::TestCase
  test "strips spaces and upcases" do
    assert_equal "DE89370400440532013000", BankAccountIdentifiable.normalize("de89 3704 0044 0532 0130 00") # pipelock:ignore IBAN
  end

  test "strips tabs, newlines, and non-breaking spaces" do
    assert_equal "DE89370400440532013000", BankAccountIdentifiable.normalize("de89\t3704\n0044 0532 0130 00") # pipelock:ignore IBAN
  end

  test "strips dots" do
    assert_equal "DE89370400440532013000", BankAccountIdentifiable.normalize("DE89.3704.0044.0532.0130.00") # pipelock:ignore IBAN
  end

  test "strips dashes" do
    assert_equal "DE89370400440532013000", BankAccountIdentifiable.normalize("DE89-3704-0044-0532-0130-00") # pipelock:ignore IBAN
  end

  test "strips any other punctuation, keeping only letters and digits" do
    assert_equal "DE89370400440532013000", BankAccountIdentifiable.normalize("DE89/3704:0044,0532;0130'00") # pipelock:ignore IBAN
  end

  test "leaves a blank value as nil" do
    assert_nil BankAccountIdentifiable.normalize("")
    assert_nil BankAccountIdentifiable.normalize(nil)
    assert_nil BankAccountIdentifiable.normalize("   ")
    assert_nil BankAccountIdentifiable.normalize("...")
  end

  test "checks IBAN check digits" do
    assert BankAccountIdentifiable.valid_iban?("DE89370400440532013000") # pipelock:ignore IBAN
    refute BankAccountIdentifiable.valid_iban?("DE88370400440532013000") # pipelock:ignore IBAN
    refute BankAccountIdentifiable.valid_iban?("12345678")
  end

  test "an account keeps an IBAN without clearing code" do
    account = accounts(:depository)
    account.update!(account_identifier: "de89 3704 0044 0532 0130 00", bank_bic: "cobadeffxxx", # pipelock:ignore IBAN
                    bank_clearing_system: "DEBLZ", bank_clearing_member_id: "37040044")

    assert_equal "DE89370400440532013000", account.account_identifier # pipelock:ignore IBAN
    assert_equal "IBAN", account.account_identifier_scheme
    assert_equal "COBADEFFXXX", account.bank_bic
    assert_nil account.bank_clearing_system
    assert_nil account.bank_clearing_member_id
  end

  test "an account number keeps its scheme and clearing code" do
    account = accounts(:depository)
    account.update!(account_identifier: "1234 5678", account_identifier_scheme: "BBAN",
                    bank_clearing_system: "AUBSB", bank_clearing_member_id: "062-000")

    assert_equal [ "12345678", "BBAN", "AUBSB", "062000" ],
      account.reload.values_at(:account_identifier, :account_identifier_scheme, :bank_clearing_system, :bank_clearing_member_id)
    assert_equal "5678", account.account_identifier_last4
  end

  test "rejects a malformed IBAN, BIC or clearing code" do
    account = accounts(:depository)

    refute account.update(account_identifier: "DE88370400440532013000") # pipelock:ignore IBAN
    assert account.errors.added?(:account_identifier, :invalid)

    refute account.update(account_identifier: "12345678", account_identifier_scheme: "BBAN",
                          bank_clearing_system: "USABA", bank_clearing_member_id: "1234")
    assert account.errors.added?(:bank_clearing_member_id, :invalid)

    refute account.update(account_identifier: "DE89370400440532013000", bank_bic: "NOPE") # pipelock:ignore IBAN
    assert account.errors.added?(:bank_bic, :invalid)
  end

  test "a blank identifier clears the whole identification" do
    account = accounts(:depository)
    account.update!(account_identifier: "12345678", account_identifier_scheme: "BBAN",
                    bank_clearing_system: "GBDSC", bank_clearing_member_id: "404784", bank_bic: "MIDLGB22")

    account.update!(account_identifier: "")

    assert_equal [ nil ] * 6, account.reload.values_at(*BankAccountIdentifiable::IDENTIFICATION_ATTRIBUTES)
  end

  test "identifier, BIC and clearing code are encrypted at rest" do
    skip "encryption not configured" unless Account.encryption_ready?
    account = accounts(:depository)
    account.update!(account_identifier: "12345678", account_identifier_scheme: "BBAN",
                    bank_clearing_system: "AUBSB", bank_clearing_member_id: "062000", bank_bic: "CTBAAU2S")

    %i[account_identifier bank_bic bank_clearing_member_id].each do |attribute|
      refute_includes account.read_attribute_before_type_cast(attribute).to_s, account.public_send(attribute)
    end
    assert_equal "BBAN", account.read_attribute_before_type_cast(:account_identifier_scheme)
  end

  test "matches the same account at the same bank only" do
    account = accounts(:depository)
    account.update!(account_identifier: "12345678", account_identifier_scheme: "BBAN",
                    bank_clearing_system: "AUBSB", bank_clearing_member_id: "062000")

    assert account.same_bank_account_as?(scheme: "BBAN", identifier: "12345678")
    assert account.same_bank_account_as?(scheme: "BBAN", identifier: "12345678", clearing_system: "AUBSB", clearing_member_id: "062000")
    refute account.same_bank_account_as?(scheme: "BBAN", identifier: "12345678", clearing_system: "AUBSB", clearing_member_id: "062001")
    refute account.same_bank_account_as?(scheme: "OTHER", identifier: "12345678")
  end

  test "checks ABA routing number check digits" do
    assert BankAccountIdentifiable.valid_aba_routing_number?("021000021")
    refute BankAccountIdentifiable.valid_aba_routing_number?("021000022")
    refute BankAccountIdentifiable.valid_aba_routing_number?("02100002")
  end

  test "an account number's bank code has to pass its system's check" do
    account = accounts(:depository)

    assert account.update(account_identifier: "12345678", account_identifier_scheme: "BBAN")
    assert_nil account.reload.bank_clearing_member_id

    refute account.update(account_identifier: "12345678", account_identifier_scheme: "BBAN",
                          bank_clearing_system: "USABA", bank_clearing_member_id: "021000022")
    assert account.errors.added?(:bank_clearing_member_id, :invalid)

    assert account.update(account_identifier: "12345678", account_identifier_scheme: "BBAN",
                          bank_clearing_system: "USABA", bank_clearing_member_id: "021000021")
  end

  test "an account number follows the format of its bank code system" do
    account = accounts(:depository)

    refute account.update(account_identifier: "12345", account_identifier_scheme: "BBAN",
                          bank_clearing_system: "GBDSC", bank_clearing_member_id: "404784")
    assert account.errors.added?(:account_identifier, :invalid)

    refute account.update(account_identifier: "ABC12345", account_identifier_scheme: "BBAN",
                          bank_clearing_system: "AUBSB", bank_clearing_member_id: "062000")
    assert account.errors.added?(:account_identifier, :invalid)

    assert account.update(account_identifier: "12345678", account_identifier_scheme: "BBAN",
                          bank_clearing_system: "GBDSC", bank_clearing_member_id: "404784")
  end

  test "a UK account number may have 6 to 10 digits" do
    account = accounts(:depository)

    %w[123456 1234567 12345678 123456789 0123456789].each do |number|
      assert account.update(account_identifier: number, account_identifier_scheme: "BBAN",
                            bank_clearing_system: "GBDSC", bank_clearing_member_id: "601613"), number
    end
    refute account.update(account_identifier: "01234567890", account_identifier_scheme: "BBAN",
                          bank_clearing_system: "GBDSC", bank_clearing_member_id: "601613")
  end

  test "another identifier takes letters and digits without a bank code" do
    account = accounts(:depository)

    assert account.update(account_identifier: "ab-1234", account_identifier_scheme: "OTHER")
    assert_equal "AB1234", account.reload.account_identifier
  end

  test "keeps a scheme code it doesn't offer, with its issuer" do
    account = accounts(:depository)

    assert account.update(account_identifier: "123456", account_identifier_scheme: "cuid", account_identifier_issuer: " CHIPS ")
    account.reload
    assert_equal [ "123456", "CUID", "CHIPS" ],
      account.values_at(:account_identifier, :account_identifier_scheme, :account_identifier_issuer)

    refute account.update(account_identifier: "123456", account_identifier_scheme: "NOT A CODE")
  end

  test "an IBAN has no issuer" do
    account = accounts(:depository)

    assert account.update(account_identifier: "GB82WEST12345698765432", account_identifier_scheme: "IBAN", account_identifier_issuer: "X") # pipelock:ignore IBAN
    assert_nil account.reload.account_identifier_issuer
  end

  test "refuses a masked identifier" do
    account = accounts(:depository)

    [ "GB82 **** **** 5432", "XXXX XXXX 1234", "\u2022\u2022\u2022\u2022 1234" ].each do |masked|
      refute account.update(account_identifier: masked, account_identifier_scheme: "OTHER"), masked
      assert account.errors.added?(:account_identifier, :invalid)
    end

    refute account.update(account_identifier: "1234", account_identifier_scheme: "MIBN")
    refute account.update(account_identifier: "1234", account_identifier_scheme: "CPAN")
    refute account.update(account_identifier: "1234", account_identifier_scheme: "MPAN")
    refute account.update(account_identifier: "1234", account_identifier_scheme: "TXID")
  end

  test "an IBAN has its country's length" do
    refute BankAccountIdentifiable.valid_iban?("DE813704004405320130000") # pipelock:ignore IBAN
    assert BankAccountIdentifiable.valid_iban?("DE89370400440532013000") # pipelock:ignore IBAN
  end

  test "an IBAN needs a country from the registry" do
    refute BankAccountIdentifiable.valid_iban?("ZZ22370400440532013000") # pipelock:ignore IBAN
  end

  test "a valid IBAN with a run of X is not taken for a mask" do
    account = accounts(:depository)

    assert account.update(account_identifier: "GB85 XXXX 6016 1331 9268 19", account_identifier_scheme: "IBAN") # pipelock:ignore IBAN
    assert_equal "GB85XXXX60161331926819", account.reload.account_identifier # pipelock:ignore IBAN
  end

  test "a masked identifier stays refused when validated again" do
    account = accounts(:depository)
    account.assign_attributes(account_identifier: "GB82 **** **** 5432", account_identifier_scheme: "OTHER")

    refute account.valid?
    refute account.valid?
    refute account.save
  end

  test "an issuer counts in matching only when both sides have one" do
    account = accounts(:depository)
    account.update!(account_identifier: "123456", account_identifier_scheme: "CUID", account_identifier_issuer: "CHIPS")

    assert account.same_bank_account_as?(scheme: "CUID", identifier: "123456")
    assert account.same_bank_account_as?(scheme: "CUID", identifier: "123456", issuer: "CHIPS")
    refute account.same_bank_account_as?(scheme: "CUID", identifier: "123456", issuer: "OTHERBANK")
    refute account.same_bank_account_as?(scheme: "OTHER", identifier: "123456")
  end
end
