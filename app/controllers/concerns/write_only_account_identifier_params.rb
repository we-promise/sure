module WriteOnlyAccountIdentifierParams
  extend ActiveSupport::Concern

  REMOVE_FLAG = :remove_account_identifier

  private
    # The form never pre-fills the stored (decrypted) account identifier, so
    # a blank field on update means "unchanged", not "clear it"; otherwise
    # every edit that doesn't retype the number would wipe it. The scheme,
    # BIC and bank code go with the number as one identification: changing
    # them without a new number would relabel or move the stored one, and a
    # new number replaces all of them. The remove toggle, shown only once
    # something is stored, is the only way to clear it. A value that
    # normalizes to nothing (just "-" or spaces) counts as blank.
    def resolve_write_only_account_identifier(params_hash)
      params_hash = params_hash.to_h.with_indifferent_access
      clear = ActiveModel::Type::Boolean.new.cast(params_hash.delete(REMOVE_FLAG))

      if clear
        BankAccountIdentifiable::IDENTIFICATION_ATTRIBUTES.each { |attribute| params_hash[attribute] = nil }
      elsif BankAccountIdentifiable.normalize(params_hash[:account_identifier]).nil?
        BankAccountIdentifiable::IDENTIFICATION_ATTRIBUTES.each { |attribute| params_hash.delete(attribute) }
      else
        # A typed number has no issuer; one left over from a provider's
        # proprietary scheme would otherwise stick to it.
        params_hash[:account_identifier_issuer] = nil
      end
      params_hash
    end
end
