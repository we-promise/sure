module BankAccountIdentificationHelper
  # The scheme and clearing system the form preselects: the submitted ones
  # (after a validation error), the stored ones, or
  # else what a family in this country most likely has. A country with a
  # domestic clearing system gets "account number with bank code", every
  # other one IBAN.
  def bank_account_identification_defaults(record, country)
    clearing_system = record.bank_clearing_system.presence || record.bank_clearing_system_in_database ||
      BankAccountIdentifiable.default_clearing_system_for(country)
    scheme = record.account_identifier_scheme.presence || record.account_identifier_scheme_in_database ||
      (BankAccountIdentifiable.default_clearing_system_for(country) ? "BBAN" : "IBAN")

    { scheme: scheme, clearing_system: clearing_system || "OTHER" }
  end

  # A scheme a provider stored that the form doesn't offer (an ISO code or a
  # proprietary one) is listed by its code, so the form shows it as it is.
  def bank_account_scheme_options(record)
    options = BankAccountIdentifiable::SCHEMES.map { |scheme| [ t("bank_account_identification.fields.schemes.#{scheme}"), scheme ] }
    [ record.account_identifier_scheme_in_database, record.account_identifier_scheme ].compact_blank.uniq.each do |scheme|
      options << [ scheme, scheme ] if BankAccountIdentifiable::SCHEMES.exclude?(scheme)
    end
    options
  end

  def bank_clearing_system_options
    BankAccountIdentifiable::CLEARING_SYSTEMS.keys.map do |code|
      [ t("bank_account_identification.fields.clearing_systems.#{code}"), code ]
    end
  end
end
