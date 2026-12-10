# frozen_string_literal: true

# Fills a linked card's details from Pluggy, as Plaid's CreditProcessor does:
# the available credit and the minimum payment on every sync, the due and
# closing days only while the card has none. The latest bill (GET /bills)
# comes first; the account's creditData covers a connection that lists no
# bills. Its availableCreditLimit is what the bank shows as available, which
# counts a limit the holder lowered in the bank's app. A detail the user
# locked is left alone.
class PluggyAccount::CardDetailsProcessor
  include PluggyAccount::DataHelpers

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    return unless account&.accountable_type == "CreditCard"

    bill = pluggy_account.bills.latest || {}
    return if bill.empty? && credit_data.empty?

    attributes = {
      available_credit: money(credit_data["availableCreditLimit"]),
      minimum_payment: money(bill[:minimumPaymentAmount] || credit_data["minimumPayment"]),
      due_day: blank_day(:due_day, bill[:dueDate] || credit_data["balanceDueDate"]),
      statement_close_day: blank_day(:statement_close_day, bill[:billClosingDate] || credit_data["balanceCloseDate"])
    }.compact.reject { |attribute, _| card.locked?(attribute) }

    Account::ProviderImportAdapter.new(account).update_accountable_attributes(attributes: attributes, source: "pluggy")
  end

  private
    attr_reader :pluggy_account

    def account
      pluggy_account.current_account
    end

    def card
      account.accountable
    end

    def credit_data
      @credit_data ||= (pluggy_account.raw_payload.presence || {}).to_h.deep_stringify_keys["creditData"] || {}
    end

    def money(value)
      parse_decimal(value)&.round(2)
    end

    def blank_day(attribute, raw_date)
      return if card.public_send(attribute).present?

      parse_date(raw_date)&.day
    end
end
