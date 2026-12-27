module Accountable
  extend ActiveSupport::Concern

  TYPES = %w[Depository Investment Crypto Property Vehicle OtherAsset CreditCard Loan OtherLiability]

  # Define empty hash to ensure all accountables have this defined
  SUBTYPES = {}.freeze

  def self.from_type(type)
    return nil unless TYPES.include?(type)
    type.constantize
  end

  included do
    include Enrichable

    has_one :account, as: :accountable, touch: true

    # Subtype changes made outside the account form (provider syncs update the
    # accountable directly) still move the account to the new default.
    after_update :refresh_account_liquidity, if: :saved_change_to_subtype?
  end

  class_methods do
    def classification
      raise NotImplementedError, "Accountable must implement #classification"
    end

    def icon
      raise NotImplementedError, "Accountable must implement #icon"
    end

    def color
      raise NotImplementedError, "Accountable must implement #color"
    end

    # Given a subtype, look up the label for this accountable type
    # Uses i18n with fallback to hardcoded SUBTYPES values
    def subtype_label_for(subtype, format: :short)
      return nil if subtype.nil?

      label_type = format == :long ? :long : :short
      fallback = self::SUBTYPES.dig(subtype, label_type)

      I18n.t(
        "#{name.underscore.pluralize}.subtypes.#{subtype}.#{label_type}",
        default: fallback
      )
    end

    # Convenience method for getting the short label
    def short_subtype_label_for(subtype)
      subtype_label_for(subtype, format: :short)
    end

    # Convenience method for getting the long label
    def long_subtype_label_for(subtype)
      subtype_label_for(subtype, format: :long)
    end

    # Default availability for an account of this type and subtype. Override
    # per accountable; see Account::Liquidity.
    def default_liquidity_for(_subtype)
      "immediate"
    end

    # Whether the availability can be chosen per account. A vehicle stays at
    # its default ("long_term"): a level or a release date means nothing for
    # a car.
    def liquidity_selectable?
      true
    end

    # Tax treatment a subtype brings with it, nil when the type has none.
    def default_tax_treatment_for(_subtype)
      nil
    end

    def rules_for(subtype)
      subtype = subtype.presence

      Accountable::Rules.new(
        accountable_type: name,
        subtype: subtype,
        liquidity: default_liquidity_for(subtype).to_s,
        tax_treatment: default_tax_treatment_for(subtype)
      )
    end

    def subtype_options_for_select
      self::SUBTYPES.keys.map { |subtype| [ long_subtype_label_for(subtype), subtype ] }
    end

    def favorable_direction
      classification == "asset" ? "up" : "down"
    end

    def singular_display_name
      I18n.t("accounts.types.#{name.underscore}", default: legacy_singular_display_name)
    end

    def display_name
      I18n.t("accounts.types_plural.#{name.underscore}", default: -> { legacy_display_name })
    end

    def legacy_display_name
      return singular_display_name if name.in?([ "Depository", "Crypto" ])

      singular_display_name.pluralize
    end

    def legacy_singular_display_name
      case name
      when "Depository"
        "Cash"
      when "Crypto"
        "Crypto"
      else
        name.underscore.humanize
      end
    end

    # Sums the balances of all active accounts of this type, converting foreign currencies to the family's currency.
    # @return [BigDecimal] total balance in the family's currency
    def balance_money(family)
      accounts = family.accounts.active.where(accountable_type: self.name).to_a

      foreign_currencies = accounts.filter_map { |a| a.currency if a.currency != family.currency }
      rates = ExchangeRate.rates_for(foreign_currencies, to: family.currency, date: Date.current)

      accounts.sum(BigDecimal(0)) { |account|
        if account.currency == family.currency
          account.balance
        else
          # No rate at all: left out, not counted at 1.
          rate = rates[account.currency]
          rate ? account.balance * rate : 0
        end
      }
    end
  end

  def singular_display_name
    self.class.singular_display_name
  end

  def display_name
    self.class.display_name
  end

  def balance_display_name
    "account value"
  end

  def opening_balance_display_name
    "opening balance"
  end

  def icon
    self.class.icon
  end

  def color
    self.class.color
  end

  def classification
    self.class.classification
  end

  private
    def refresh_account_liquidity
      # A provider may have cached the account before a manual override.
      # Read the current choice under lock inside the subtype update transaction.
      Account.lock.find_by(accountable: self)&.refresh_default_liquidity!
    end
end
