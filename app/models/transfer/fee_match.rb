# Manual suggestions only. A rate difference can be a spread rather than a
# charge, so the user always chooses the side and confirms the breakdown.
class Transfer::FeeMatch
  class Invalid < StandardError; end

  DATE_WINDOW = 4
  MAX_FEE_FRACTION = BigDecimal("0.05")

  attr_reader :debit, :credit, :counterpart, :rate

  def self.suggestions(entry, user:)
    return [] if entry.amount.zero?

    eligible = eligible_entries(user)
    return [] unless eligible.exists?(id: entry.id)

    nearby = eligible.where.not(account_id: entry.account_id)
                     .where(date: (entry.date - DATE_WINDOW)..(entry.date + DATE_WINDOW))
                     .where(entry.amount.positive? ? "entries.amount < 0" : "entries.amount > 0")
                     .preload(:account).to_a

    base = user.family.primary_currency_code
    rates = comparison_rates(entry, nearby, base)
    nearby.filter_map do |other|
      debit, credit = entry.amount.positive? ? [ entry, other ] : [ other, entry ]
      rate = rate_for(debit, credit, rates, base)
      next unless rate

      gap = debit.amount * rate + credit.amount
      next unless gap.positive? && gap <= debit.amount * rate * MAX_FEE_FRACTION

      match = new(debit, credit, other, rate, user)
      match if match.sides.any?
    end.sort_by { |match| [ match.cross_currency? ? 1 : 0, (entry.date - match.counterpart.date).abs, match.counterpart.id ] }
  end

  # Use the debit date, like the regular matcher. Batch the direct and
  # family-currency quotes and also accept a stored inverse. No provider calls.
  def self.comparison_rates(entry, nearby, base)
    currencies = (nearby.map(&:currency) << entry.currency).uniq
    return {} if currencies.one?

    currencies |= [ base ]
    dates = entry.amount.positive? ? entry.date : nearby.map(&:date).uniq
    ExchangeRate.where(from_currency: currencies, to_currency: currencies, date: dates)
                .pluck(:date, :from_currency, :to_currency, :rate)
                .to_h { |date, from, to, rate| [ [ date, from, to ], rate ] }
  end

  def self.rate_for(debit, credit, rates, base)
    date, from, to = debit.date, debit.currency, credit.currency
    return 1.to_d if from == to

    direct = rates[[ date, from, to ]]
    return direct if direct

    source = from == base ? 1.to_d : rates[[ date, from, base ]]
    destination = to == base ? 1.to_d : rates[[ date, to, base ]]
    return source / destination if source && destination

    inverse = rates[[ date, to, from ]]
    1 / inverse if inverse
  end

  def self.eligible_entries(user)
    accounts = user.family.accounts.writable_by(user).visible
    transactions = Transaction.where(transfer_id: nil, kind: :standard)
                              .where.missing(:transfer_as_inflow, :transfer_as_outflow, :transfer_as_matched_fee)
                              .excluding_pending
    Entry.where(account_id: accounts.select(:id), entryable_type: "Transaction", entryable_id: transactions.select(:id),
                parent_entry_id: nil, excluded: false)
         .joins(:account).where("entries.currency = accounts.currency").excluding_split_parents
  end

  private_class_method :comparison_rates, :rate_for

  def initialize(debit, credit, counterpart, rate, user)
    @debit, @credit, @counterpart, @rate, @user = debit, credit, counterpart, rate, user
  end

  def cross_currency?
    debit.currency != credit.currency
  end

  def sides
    [ debit, credit ].select do |leg|
      fee = fee_for(leg)
      next false if leg.reconciled? || leg.statement_reconciled? || !fee.positive?
      next false if leg == debit && fee >= debit.amount

      cross_currency? || debit.amount + credit.amount == fee
    end
  end

  def fee_for(leg)
    difference = debit.amount * rate + credit.amount
    difference /= rate if leg == debit
    difference.round([ Money::Currency.new(leg.currency).default_precision, 4 ].min).to_d
  end

  def existing_fees_for(leg)
    existing_fees.select { |fee| fee.account_id == leg.account_id }
  end

  def existing_fees
    @existing_fees ||= sides.flat_map do |leg|
      self.class.eligible_entries(@user)
        .where(account_id: leg.account_id, amount: fee_for(leg), date: (leg.date - DATE_WINDOW)..(leg.date + DATE_WINDOW))
        .where.not(id: [ debit.id, credit.id ]).order(:date, :id).preload(:account).to_a
    end
  end

  # Sign the displayed amounts and fee choice, including the version of any
  # existing expense. A changed entry or rate needs a fresh review.
  def review_for(leg, existing: nil)
    verifier.generate(snapshot(leg, existing), expires_in: 15.minutes)
  end

  def confirm!(review:)
    data = verifier.verified(review.to_s)
    raise Invalid unless data && data["user"] == @user.id
    raise Invalid if data["existing"] && existing_fees.none? { |fee| fee.id == data["existing"] }

    Transfer.uncached do
      Transfer.transaction(requires_new: true) do
        Entry.lock_for_bulk_update!([ debit.id, credit.id, data["existing"] ].compact)
        anchor = counterpart == debit ? credit : debit
        fresh = self.class.suggestions(anchor.reload, user: @user).find { |match| match.counterpart == counterpart }
        raise Invalid unless fresh

        fresh.apply_review!(data)
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    raise unless e.record.is_a?(Transfer)
    raise unless %i[inflow_transaction_id outflow_transaction_id].any? { |attr| e.record.errors.of_kind?(attr, :taken) }

    raise Invalid
  rescue ActiveRecord::RecordNotFound, ActiveRecord::RecordNotUnique, ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
    raise Invalid
  end

  protected
    def apply_review!(data)
      leg = sides.find { |side| side.id == data["leg"] }
      raise Invalid unless leg

      existing = existing_fees_for(leg).find { |fee| fee.id == data["existing"] } if data["existing"]
      raise Invalid unless snapshot(leg, existing) == data

      principal, fee = separate_fee!(leg, existing)
      outflow = leg == debit ? principal : debit
      inflow = leg == credit ? principal : credit
      transfer = Transfer.create!(outflow_transaction: outflow.transaction, inflow_transaction: inflow.transaction,
                                  amount: outflow.amount, status: :confirmed, matched_fee_transaction: fee.transaction)
      transfer.confirm!
      transfer
    end

  private
    def verifier
      Rails.application.message_verifier("transfer-fee-match")
    end

    def snapshot(leg, existing)
      {
        "user" => @user.id, "leg" => leg.id, "existing" => existing&.id,
        "rate" => rate.to_s("F"), "fee" => fee_for(leg).to_s("F"),
        "entries" => [ debit, credit ].map { |entry| entry_snapshot(entry) },
        "charges" => existing_fees_for(leg).map { |entry| entry_snapshot(entry) }
      }
    end

    def entry_snapshot(entry)
      [ entry.cache_key_with_version, entry.account_id, entry.amount.to_s("F"), entry.currency, entry.date.iso8601 ]
    end

    def separate_fee!(leg, existing)
      amount = fee_for(leg)
      # Subtracting a charge from a negative credit grosses up the deposit.
      principal = leg.amount - amount
      if existing
        # The fee is already booked separately. Remove its duplicate from
        # the gross leg, retaining the imported fee and its own metadata.
        leg.update!(amount: principal, user_modified: true)
        return [ leg, existing ]
      end

      category = @user.family.categories.find_or_create_by!(name: I18n.t(Category::FEES_NAME_KEY))
      leg.split!([
        { name: leg.name, amount: principal, notes: leg.notes, category_id: leg.transaction.category_id, tag_ids: leg.transaction.tag_ids },
        { name: category.name, amount: amount, category_id: category.id }
      ])
    end
end
