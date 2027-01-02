# Finds a card's annual fee in its own transactions. A fee charge refunded
# for most of its amount soon after was waived (e.g. a downgrade). The
# largest charge of the latest year that wasn't waived gives the amount and
# the date it renews, the most recent one on a tie. If every charge was
# waived, the largest waived one still gives the renewal date.
# Only posted entries in the card's own currency count, so the amount stored
# on the card is always in that currency. An excluded entry doesn't count, and
# a split one counts once, as the charge the bank made.
class CreditCard::AnnualFeeDetector
  FEE_PATTERN = /\b(annual|renewal)\s+(membership\s+)?fee\b|\bmembership\s+fee\b/i
  # A credit that doesn't repeat the fee's wording counts only when its name
  # is made of these words ("Fee Refund"), not "Late Fee Refund" or a card
  # perk such as "Airline Fee Credit".
  GENERIC_CREDIT_WORDS = %w[fee fees refund refunded credit reversal reversed adjustment adjusted waiver waived].freeze
  LOOKBACK = 400.days
  # The lookback can hold two renewals of the same fee, and a renewal can post
  # a few days short of a year after the last one.
  RENEWAL_CYCLE = 360
  REFUND_WINDOW = 90

  Result = Data.define(:amount, :date, :refunded)

  attr_reader :card, :as_of

  def initialize(card, as_of: Date.current)
    @card = card
    @as_of = as_of
  end

  def detect
    charges = fee_charges
    return nil if charges.empty?

    waived = waived_charges(charges)
    kept = charges - waived
    charge = latest_year(kept.presence || waived).max_by { |e| [ e.amount, e.date ] }
    Result.new(amount: charge.amount, date: charge.date, refunded: kept.empty?)
  end

  # Fills in whatever the card doesn't have yet. Returns the detection, or nil.
  def apply!
    result = detect
    return nil unless result

    # The lock reloads the card, so a value saved since it was loaded is
    # kept. Each field, and each part of the date, is filled in only when
    # it's still missing and the user didn't clear it.
    card.with_lock do
      fill(:annual_fee, result.amount) unless result.refunded
      fill(:annual_fee_month, result.date.month)
      fill(:annual_fee_day, result.date.day)
      card.save! if card.changed?
    end
    result
  end

  private
    def fill(attribute, value)
      card[attribute] = value if card[attribute].blank? && card.enrichable?(attribute)
    end

    def latest_year(charges)
      latest = charges.map(&:date).max
      charges.select { |charge| charge.date > latest - RENEWAL_CYCLE }
    end

    def fee_named_entries
      @fee_named_entries ||= card.account.entries
        .excluding_pending
        .not_excluded_or_split_parent
        .where(parent_entry_id: nil)
        .where(entryable_type: "Transaction", currency: card.account.currency, date: (as_of - LOOKBACK)..as_of)
        .where("entries.name ILIKE ?", "%fee%")
        .to_a
    end

    def fee_charges
      fee_named_entries.select { |e| e.amount.positive? && e.name.to_s.match?(FEE_PATTERN) }
    end

    def fee_credits
      fee_named_entries.select do |e|
        e.amount.negative? && (e.name.match?(FEE_PATTERN) || (e.name.downcase.scan(/[a-z]+/) - GENERIC_CREDIT_WORDS).empty?)
      end
    end

    # Each credit waives one charge, the closest in amount and then the most
    # recent, so refunding one of two fees leaves the other in place.
    def waived_charges(charges)
      fee_credits.sort_by(&:amount).each_with_object([]) do |credit, waived|
        match = (charges - waived)
          .select { |charge| refunds?(credit, charge) }
          .min_by { |charge| [ (charge.amount + credit.amount).abs, credit.date - charge.date ] }
        waived << match if match
      end
    end

    def refunds?(credit, charge)
      credit.date.between?(charge.date, charge.date + REFUND_WINDOW) && credit.amount.abs >= charge.amount * 0.5
    end
end
