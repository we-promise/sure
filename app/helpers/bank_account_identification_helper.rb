module BankAccountIdentificationHelper
  # The scheme and clearing system the form preselects: the stored ones, or
  # else what a family in this country most likely has. A country with a
  # domestic clearing system gets "account number with bank code", every
  # other one IBAN.
  def bank_account_identification_defaults(record, country)
    clearing_system = record.bank_clearing_system_in_database ||
      BankAccountIdentifiable.default_clearing_system_for(country)
    scheme = record.account_identifier_scheme_in_database ||
      (BankAccountIdentifiable.default_clearing_system_for(country) ? "BBAN" : "IBAN")

    { scheme: scheme, clearing_system: clearing_system || "OTHER" }
  end

  def bank_account_scheme_options
    BankAccountIdentifiable::SCHEMES.map { |scheme| [ t("bank_account_identification.fields.schemes.#{scheme}"), scheme ] }
  end

  def bank_clearing_system_options
    BankAccountIdentifiable::CLEARING_SYSTEMS.keys.map do |code|
      [ t("bank_account_identification.fields.clearing_systems.#{code}"), code ]
    end
  end
end
