module Transaction::Refundable
  extend ActiveSupport::Concern

  included do
    belongs_to :refund_of, class_name: "Transaction", optional: true
    has_many :purchase_refunds, class_name: "Transaction", foreign_key: :refund_of_id, inverse_of: :refund_of

    validate :valid_refund_relationship
    validate :refund_not_before_purchase
    after_update :detach_recurring_allocations_after_refund
    before_destroy :convert_linked_refunds_to_income
  end

  def refundable?
    # `transfer` is the matched Transfer record, not `transfer?`. An unpaired
    # cc_payment leg has no Transfer yet and may be corrected to a refund; once
    # matched, the Transfer owns its kind and it is no longer refundable.
    (standard? || refund? || cc_payment?) && !transfer && entry&.amount&.negative? && !pending? && !entry.split_parent? && !entry.excluded?
  end

  def refundable_purchase?
    standard? && !transfer && entry&.amount&.positive? && !pending? && !entry.split_parent? && !entry.excluded?
  end

  def refund_linked?
    refund_of_id.present? || purchase_refunds.exists?
  end

  def mark_as_refund!(purchase: nil)
    self.class.transaction do
      # Splitting takes the same transaction lock. Reload both records under
      # deterministic locks so validation never uses pre-lock associations.
      [ self, purchase ].compact.uniq.sort_by { |record| record.id.to_s }.each(&:lock!)
      # Allocation writes take the occurrence then entry advisory lock. Take
      # the same locks in the same order before changing the classification so
      # a concurrent confirmation cannot create a payment that this refund
      # misses, and the second writer sees the first writer's committed state.
      RecurringTransaction::Allocator.lock_refund_classification!(entry)
      unless refundable?
        errors.add(:base, :invalid_refund)
        raise ActiveRecord::RecordInvalid, self
      end

      self.extra = extra.merge("refund" => { "previous_kind" => kind }) unless refund?
      # Writable-purchase lookup is enforced in controllers; guard direct
      # model calls too when a user context is present.
      if purchase&.entry&.account_id && Current.user &&
          !Account.writable_by(Current.user).exists?(id: purchase.entry.account_id)
        errors.add(:refund_of, :invalid)
        raise ActiveRecord::RecordInvalid, self
      end

      self.kind = "refund"
      self.refund_of = purchase
      self.category = purchase.category if purchase&.category
      # Concern 6: a linked refund total cannot exceed the purchase.
      refund_total_within_purchase
      save!
      lock_attr!(:kind)
      lock_attr!(:refund_of_id)
      lock_attr!(:category_id) if purchase&.category
      entry.mark_user_modified!
    end
  end

  def clear_refund!
    with_lock do
      # A second clear may reach here after the first restored the previous
      # kind. with_lock reloads first, so leave that restoration alone.
      return unless refund?

      previous_kind = extra.dig("refund", "previous_kind").presence_in(%w[standard cc_payment]) || "standard"
      update!(kind: previous_kind, refund_of: nil, extra: extra.except("refund"))
      # Undo is still an explicit classification choice; provider enrichment
      # must not replace it on the next sync.
      lock_attr!(:kind)
      lock_attr!(:refund_of_id)
      entry.mark_user_modified!
    end
  end

  # Callers rendering purchase details pass only refunds accessible to the viewer.
  # Missing dated rates deliberately raise Money::ConversionError.
  class_methods do
    # Sum of linked refunds for +purchase+, in purchase currency, positive.
    def linked_refund_total(purchase, exclude_transaction_id: nil)
      currency = purchase.entry.currency
      refunds = purchase.purchase_refunds.to_a.reject { |r| r.id == exclude_transaction_id }
      refunds.sum { |refund| refund_amount_in(currency, refund) }
    end

    def refund_amount_in(currency, refund)
      entry = refund.entry
      amount = entry&.amount
      return BigDecimal("0") if amount.nil?

      return (-amount).to_d if entry.currency == currency

      Money.new(-amount, entry.currency).exchange_to(currency, date: entry.date).amount.to_d
    rescue Money::ConversionError
      BigDecimal("0")
    end
  end

  def purchase_net_cost_money(refunds: purchase_refunds.includes(:entry))
    refunds.reduce(entry.amount_money) do |net, refund|
      converted = if block_given?
        yield refund.entry.amount_money, entry.currency, refund.entry.date
      else
        refund.entry.amount_money.exchange_to(entry.currency, date: refund.entry.date)
      end
      net + converted
    end
  end

  private
    # A refund can never exceed its purchase, and lowering the purchase can
    # never leave linked refunds above it. Checked when either side is edited.
    def refund_total_within_purchase
      if refund?
        purchase = refund_of
        return unless purchase&.entry && entry && purchase.refundable_purchase?

        total = self.class.linked_refund_total(purchase, exclude_transaction_id: id) +
          self.class.refund_amount_in(purchase.entry.currency, self)
        purchase_amount = purchase.entry.amount.to_d
        errors.add(:base, :refund_exceeds_purchase) if total > purchase_amount + BigDecimal("0.0001")
      elsif !refund? && purchase_refunds.exists?
        # The purchase amount itself changed; existing linked refunds must
        # still fit under it.
        return if entry.nil? || entry.amount.nil?

        total = self.class.linked_refund_total(self)
        purchase_amount = entry.amount.to_d
        errors.add(:base, :refund_exceeds_purchase) if total > purchase_amount + BigDecimal("0.0001")
      end
    end

    # A refund cannot be dated before its purchase.
    def refund_not_before_purchase
      return unless refund? && refund_of&.entry && entry&.date

      errors.add(:base, :refund_before_purchase) if entry.date < refund_of.entry.date
    end

    # Deleting a purchase turns its linked refunds back into ordinary income;
    # nothing keeps reducing spending without a purchase to point at.
    def convert_linked_refunds_to_income
      purchase_refunds.to_a.each { |refund| refund.clear_refund! }
    end

    # A refund is not a bill or income payment. Drop confirmed allocations
    # whenever this transaction becomes a refund, not only through the command,
    # so archive imports, sync and direct edits cannot leave a paid total
    # counting it.
    def detach_recurring_allocations_after_refund
      return unless saved_change_to_kind? && refund?

      RecurringTransaction::Allocator.unallocate_entry!(entry) if entry
    end

    def valid_refund_relationship
      if refund? && entry && !entry.amount.negative?
        errors.add(:base, :invalid_refund)
      end

      if refund_of
        unless refund? && refund_of != self && refund_of.refundable_purchase? &&
            entry&.account&.family_id == refund_of.entry.account.family_id
          errors.add(:refund_of, :invalid)
        end
      end

      if kind_changed? && persisted? && !standard? && purchase_refunds.exists?
        errors.add(:base, :refund_links_present)
      end
    end
end
