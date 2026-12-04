# Zakat the user has already paid: outflows from their accounts in the
# category or tag they marked as zakat, plus payments they recorded by hand.
# Transfers, pending transactions, split parents and excluded entries never
# count. Amounts are converted with stored rates only, so rendering a page
# never waits on an exchange-rate provider.
class Zakat::PaymentLedger
  Payment = Data.define(:date, :amount, :currency, :original_amount, :original_currency, :source, :name, :recipient_category, :id) do
    def converted? = !amount.nil?

    def as_json(*)
      {
        id: id, date: date, source: source, name: name, recipient_category: recipient_category,
        amount: amount&.to_f, currency: currency,
        original_amount: original_amount.to_f, original_currency: original_currency
      }
    end
  end

  attr_reader :user, :profile_record, :currency, :account_ids

  def initialize(user:, profile_record:, currency:, account_ids:)
    @user = user
    @profile_record = profile_record
    @currency = currency
    @account_ids = account_ids
  end

  def payments
    @payments ||= (transaction_payments + manual_payments).sort_by(&:date)
  end

  def between(start_date, end_date)
    payments.select { |p| p.date >= start_date && p.date <= end_date }
  end

  def total_between(start_date, end_date)
    between(start_date, end_date).sum { |p| p.amount || 0 }
  end

  def unconverted
    payments.reject(&:converted?)
  end

  def tracking_transactions?
    profile_record&.payment_category_id.present? || profile_record&.payment_tag_id.present?
  end

  private
    def transaction_payments
      return [] unless tracking_transactions? && account_ids.any?

      scope = Entry
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
        .where(account_id: account_ids, excluded: false)
        .where("entries.amount > 0")
        .where.not("transactions.kind" => Transaction::TRANSFER_KINDS)
        .excluding_pending
        .excluding_split_parents
        .excluding_scheduled

      markers = []
      binds = {}
      if profile_record.payment_category_id.present?
        markers << "transactions.category_id = :category_id"
        binds[:category_id] = profile_record.payment_category_id
      end
      if profile_record.payment_tag_id.present?
        markers << "EXISTS (SELECT 1 FROM taggings tg WHERE tg.taggable_type = 'Transaction' AND tg.taggable_id = transactions.id AND tg.tag_id = :tag_id)"
        binds[:tag_id] = profile_record.payment_tag_id
      end

      scope.where("(#{markers.join(' OR ')})", binds)
        .pluck("entries.id", "entries.date", "entries.amount", "entries.currency", "entries.name")
        .map do |id, date, amount, entry_currency, name|
          amount = BigDecimal(amount.to_s)
          Payment.new(
            id: id, date: date, amount: Zakat::Fx.convert(amount, entry_currency, currency, date),
            currency: currency, original_amount: amount, original_currency: entry_currency,
            source: "transaction", name: name, recipient_category: nil
          )
        end
    end

    def manual_payments
      ZakatPayment.where(user: user).order(:paid_on).map do |payment|
        Payment.new(
          id: payment.id, date: payment.paid_on,
          amount: Zakat::Fx.convert(payment.amount, payment.currency, currency, payment.paid_on),
          currency: currency, original_amount: payment.amount, original_currency: payment.currency,
          source: "manual", name: payment.note, recipient_category: payment.recipient_category
        )
      end
    end
end
