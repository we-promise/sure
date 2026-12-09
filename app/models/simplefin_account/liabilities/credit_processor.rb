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
      available_balance = simplefin_account.available_balance

      if available_balance.present?
        remaining_credit = parse_decimal(available_balance)
        if remaining_credit >= 0
          attributes = { available_credit: remaining_credit }
          attributes[:available_credit_meaning] = "remaining" if account.accountable&.respond_to?(:available_credit_meaning=)

          import_adapter.update_accountable_attributes(
            attributes: attributes,
            source: "simplefin"
          )
        end
      end
    end

    def parse_decimal(value)
      return 0 unless value.present?

      case value
      when String
        BigDecimal(value)
      when Numeric
        BigDecimal(value.to_s)
      else
        BigDecimal("0")
      end
    rescue ArgumentError => e
      Rails.logger.error "Failed to parse SimpleFin credit value #{value}: #{e.message}"
      BigDecimal("0")
    end
end
