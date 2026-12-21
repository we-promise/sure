# frozen_string_literal: true

# A credit card payment that Pluggy reported on the card before the paying
# account's debit. Pluggy refreshes each account on its own, so the card's
# credit ("Pagamento recebido") can arrive a day or more ahead of the debit,
# and meanwhile it reads as uncategorized income. Automatic transfer matching
# pairs the two once the debit arrives, if their dates are within its window
# and the family hasn't turned it off.
#
# Derived on every read, never stored: the mark goes away as soon as the
# transaction is matched (it gets a transfer and stops being standard).
#
# Only the card side is marked. The paying account's debit carries the same
# Pluggy category, but it may pay a card that isn't in Sure, whose credit
# never arrives.
class PluggyAccount::CardPayment
  # Pluggy's "Credit card payment" (GET /categories). The label is matched
  # too, for rows imported before the code was kept that no sync reads again.
  PLUGGY_CATEGORY_ID = "05100000"
  PLUGGY_CATEGORY = "Credit card payment"

  # Automatic matching pairs legs dated up to 4 days apart; one more day lets
  # the paying account's next sync bring the debit in. Past this, a debit can
  # no longer be paired automatically.
  AWAITING_DEBIT_DAYS = 5

  # For an uncategorized payment: :awaiting_debit while the debit may still
  # arrive and be paired; :unmatched after that (it may have come from an
  # account that isn't in Sure); :manual_matching from the start when the
  # family turned automatic matching off, since nothing will pair it. Nil
  # otherwise: a category says the user has dealt with it.
  def self.status_for(entry)
    transaction = entry&.entryable
    return unless transaction.is_a?(Transaction) && card_payment?(entry, transaction)
    return unless transaction.category_id.nil?

    if entry.account.family.auto_match_transfers_disabled?
      :manual_matching
    elsif (Date.current - entry.date).to_i <= AWAITING_DEBIT_DAYS
      :awaiting_debit
    else
      :unmatched
    end
  end

  # Whether Pluggy calls the transaction a card payment, whatever state it
  # is in now: the rows a mark can be on.
  def self.payment_row?(transaction)
    transaction.extra.is_a?(Hash) && pluggy_card_payment?(transaction.extra["pluggy"])
  end

  def self.card_payment?(entry, transaction)
    entry.amount.negative? &&
      entry.account&.accountable_type == "CreditCard" &&
      transaction.standard? &&
      transaction.transfer.nil? &&
      transaction.extra.is_a?(Hash) &&
      pluggy_card_payment?(transaction.extra["pluggy"])
  end
  private_class_method :card_payment?

  def self.pluggy_card_payment?(pluggy)
    return false unless pluggy.is_a?(Hash)
    return pluggy["category_id"] == PLUGGY_CATEGORY_ID if pluggy["category_id"].present?

    pluggy["category"] == PLUGGY_CATEGORY
  end
  private_class_method :pluggy_card_payment?
end
