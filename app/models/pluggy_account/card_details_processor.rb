# frozen_string_literal: true

# Fills a linked card's statement details from its latest bill, as Plaid's
# CreditProcessor does: the minimum payment on every sync, the due and
# closing days only while the card has none. A detail the user locked is
# left alone.
class PluggyAccount::CardDetailsProcessor
  include PluggyAccount::DataHelpers

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    return unless account&.accountable_type == "CreditCard"

    bill = pluggy_account.bills.latest
    return if bill.nil?

    attributes = {
      minimum_payment: parse_decimal(bill[:minimumPaymentAmount])&.round(2),
      due_day: blank_day(:due_day, bill[:dueDate]),
      statement_close_day: blank_day(:statement_close_day, bill[:billClosingDate])
    }.reject { |attribute, _| card.locked?(attribute) }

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

    def blank_day(attribute, raw_date)
      return if card.public_send(attribute).present?

      parse_date(raw_date)&.day
    end
end
