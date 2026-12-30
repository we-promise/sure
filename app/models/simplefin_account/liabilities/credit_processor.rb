# SimpleFin Credit Card processor for liability-specific features
class SimplefinAccount::Liabilities::CreditProcessor
  def initialize(simplefin_account)
    @simplefin_account = simplefin_account
  end

  def process
    return unless simplefin_account.current_account&.accountable_type == "CreditCard"

    # Update credit card specific attributes if available
    update_credit_attributes
  end

  private
    attr_reader :simplefin_account

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      simplefin_account.current_account
    end

    def update_credit_attributes
      # SimpleFIN reports remaining credit in available-balance for credit cards.
      raw_available_balance = simplefin_account.read_attribute_before_type_cast(:available_balance)
      return unless raw_available_balance.present?

      remaining_credit = parse_decimal(raw_available_balance)
      if remaining_credit && remaining_credit >= 0
        attributes = { available_credit: remaining_credit }

        import_adapter.update_accountable_attributes(
          attributes: attributes,
          source: "simplefin"
        )
      end
    end

    def parse_decimal(value)
      return nil unless value.present?

      case value
      when String
        BigDecimal(value)
      when Numeric
        BigDecimal(value.to_s)
      else
        nil
      end
    rescue ArgumentError => e
      Rails.logger.error "Failed to parse SimpleFin credit value #{value}: #{e.message}"
      nil
    end
end
