# frozen_string_literal: true

# A credit card payment that Pluggy reported on the card before the paying
# account's debit. Pluggy refreshes each account on its own, so the card's
# credit ("Pagamento recebido") can arrive a day or more ahead of the debit,
# and meanwhile it reads as uncategorized income. Automatic transfer matching
# pairs the two once the debit arrives, if their dates are within its window.
#
# Derived on every read, never stored: the mark goes away as soon as the
# transaction is matched (it gets a transfer and stops being standard).
#
# Only the card side is marked. The paying account's debit carries the same
# Pluggy category, but it may pay a card that isn't in Sure, whose credit
# never arrives.
class PluggyAccount::CardPayment
  PLUGGY_CATEGORY = "Credit card payment"

  # Automatic matching pairs legs dated up to 4 days apart; one more day lets
  # the paying account's next sync bring the debit in. Past this, a debit can
  # no longer be paired automatically.
  AWAITING_DEBIT_DAYS = 5

  # :awaiting_debit while the debit may still arrive and be paired;
  # :unmatched after that, while the payment is left uncategorized (it may
  # have come from an account that isn't in Sure); nil otherwise.
  def self.status_for(entry)
    transaction = entry&.entryable
    return unless transaction.is_a?(Transaction) && card_payment?(entry, transaction)

    if (Date.current - entry.date).to_i <= AWAITING_DEBIT_DAYS
      :awaiting_debit
    elsif transaction.category_id.nil?
      :unmatched
    end
  end

  def self.card_payment?(entry, transaction)
    entry.amount.negative? &&
      entry.account&.accountable_type == "CreditCard" &&
      transaction.standard? &&
      transaction.transfer.nil? &&
      transaction.extra.is_a?(Hash) &&
      transaction.extra.dig("pluggy", "category") == PLUGGY_CATEGORY
  end
  private_class_method :card_payment?
end
