# Links an incoming transaction (the refund) to the earlier purchase it gives
# money back for. Reports leave a confirmed refund's own row out and count the
# purchase at its net cost instead, so the money is never income and lowers
# spending in the purchase's month and category. A pending refund is a
# suggestion and changes nothing until it is confirmed.
#
# The rules below run when a link is made, moved or confirmed, not on every
# later save: a bank sync that edits either side afterwards must never leave
# the link unsavable. See docs/llm-guides/refunds.md.
class Refund < ApplicationRecord
  belongs_to :inflow_transaction, class_name: "Transaction", inverse_of: :refund_as_inflow
  belongs_to :outflow_transaction, class_name: "Transaction", inverse_of: :refunds_as_outflow

  enum :status, { pending: "pending", confirmed: "confirmed" }, validate: true

  validates :inflow_transaction_id, uniqueness: true

  validate :legs_can_be_linked, if: :link_changed?
  validate :refund_fits_purchase, if: :link_changed?

  after_save :mark_inflow_as_refund, if: -> { confirmed? && (saved_change_to_status? || saved_change_to_inflow_transaction_id?) }
  after_save :touch_entries
  after_destroy :touch_entries

  # Set when the refunded total could not be checked against the purchase
  # because a currency had no exchange rate on the day. The link is still
  # allowed, so a gap in the rate feed never blocks a real refund.
  attr_reader :cap_unverified
  alias_method :cap_unverified?, :cap_unverified

  class << self
    # Locks both transactions, in id order, before a link is checked and
    # written. Two links to one purchase then can't both pass the cap, and a
    # split (Entry#split_once!, which locks the same row) can't slip in
    # between the check and the insert.
    def lock_legs(*transaction_ids)
      Transaction.where(id: transaction_ids).order(:id).lock.pluck(:id)
    end

    # Whether the current user may see all of these accounts. With no user, as
    # in a sync or a job, nothing is shown to anyone, so it's true.
    def accounts_visible?(account_ids)
      account_ids = account_ids.compact.uniq
      return true if account_ids.empty? || Current.user.nil?

      Current.user.accessible_accounts.where(id: account_ids).pluck(:id).uniq.size == account_ids.size
    end

    # The confirmed links a report counts, as SQL from FROM on, for a subquery.
    # This is the one place that says when a refund gives money back: it is
    # not excluded, pending or future-dated (as Refund#gives_back?), and the
    # report covers both accounts. `covered` builds that account condition
    # for an alias. Aliases: rf the link, rft/rfe/rfa the refund's
    # transaction, entry and account, rpe/rpa the purchase's entry and account.
    def counted_links_sql(covered:)
      <<~SQL.squish
        FROM refunds rf
        JOIN transactions rft ON rft.id = rf.inflow_transaction_id
        JOIN entries rfe ON rfe.entryable_type = 'Transaction' AND rfe.entryable_id = rf.inflow_transaction_id
        JOIN accounts rfa ON rfa.id = rfe.account_id
        JOIN entries rpe ON rpe.entryable_type = 'Transaction' AND rpe.entryable_id = rf.outflow_transaction_id
        JOIN accounts rpa ON rpa.id = rpe.account_id
        WHERE rf.status = 'confirmed'
          AND rfe.excluded = false
          AND rfe.date <= #{connection.quote(Date.current)}
          AND #{Transaction.not_pending_sql("rft")}
          AND #{covered.call("rfa")} AND #{covered.call("rpa")}
      SQL
    end

    # What the counted refunds of the purchase `purchase` (an SQL expression
    # for its transaction id) gave back, in `currency` (SQL too), each at its
    # own date. A refund with no rate is left out, as other amounts are.
    def given_back_sql(purchase:, currency:, covered:)
      rate = ExchangeRate.rate_sql(from: "rfe.currency", to: currency, on: "rfe.date")
      "COALESCE((SELECT SUM(ABS(rfe.amount) * #{rate}) #{counted_links_sql(covered:)} AND rf.outflow_transaction_id = #{purchase}), 0)"
    end

    # True for the refund `refund` (an SQL expression for its transaction id)
    # when a report counts it through its purchase, not on its own row.
    def counted_through_purchase_sql(refund:, covered:)
      "EXISTS (SELECT 1 #{counted_links_sql(covered:)} AND rf.inflow_transaction_id = #{refund})"
    end

    # The `covered` condition for a plain list of account ids.
    def covered_by(account_ids)
      ->(account) { sanitize_sql([ "#{account}.id IN (?)", Array(account_ids).presence || [ nil ] ]) }
    end

    # What counted refunds gave back to each purchase in `purchase_ids`, in
    # `currency`, for a report that covers `account_ids`.
    #
    # @return [Hash{String => BigDecimal}] purchase transaction id => amount
    def refunded_totals(purchase_ids, currency:, account_ids:)
      ids = Array(purchase_ids).compact
      return {} if ids.empty?

      given_back = given_back_sql(purchase: "purchases.id", currency: connection.quote(currency), covered: covered_by(account_ids))
      sql = sanitize_sql_array([ "SELECT purchases.id, #{given_back} FROM transactions purchases WHERE purchases.id IN (?)", ids ])

      connection.select_rows(sql).each_with_object({}) do |(purchase_id, refunded), totals|
        refunded = BigDecimal(refunded.to_s)
        totals[purchase_id] = refunded if refunded.positive?
      end
    end

    # Links `refund` to `purchase` as a confirmed refund and gives the refund
    # the purchase's category.
    #
    # @return [Refund]
    # @raise [ActiveRecord::RecordInvalid] when the pair breaks a rule
    def link!(refund:, purchase:)
      transaction do
        lock_legs(refund.id, purchase.id)
        # Reloaded under the lock, so the checks see what committed meanwhile:
        # an amount, sign, date or kind another save changed.
        [ refund, purchase ].each(&:reload)
        create!(inflow_transaction: refund, outflow_transaction: purchase, status: "confirmed").tap(&:copy_purchase_category)
      end
    end
  end

  # Confirms a suggested refund. The rules run again: either side may have
  # changed since the suggestion was made.
  def confirm!
    transaction do
      self.class.lock_legs(inflow_transaction_id, outflow_transaction_id)
      lock!
      [ inflow_transaction, outflow_transaction ].compact.each(&:reload)
      update!(status: "confirmed")
      copy_purchase_category
    end
  end

  # "Not a refund": forgets the suggestion and remembers the pair, so it is
  # never suggested again.
  def reject!
    transaction do
      RejectedRefund.find_or_create_by!(inflow_transaction_id: inflow_transaction_id, outflow_transaction_id: outflow_transaction_id)
      destroy!
    end
  end

  def refund_entry
    inflow_transaction&.entry
  end

  def purchase_entry
    outflow_transaction&.entry
  end

  # The refund's amount, positive, in the purchase's currency at the refund's
  # date. Nil when no exchange rate exists for that day.
  def amount_in_purchase_currency
    return unless refund_entry && purchase_entry

    refund_entry.amount_money.abs.exchange_to(purchase_entry.currency, date: refund_entry.date)
  rescue Money::ConversionError
    nil
  end

  # Gives the refund the purchase's category, unless the refund's category is
  # locked by the user or the purchase has none.
  def copy_purchase_category
    category_id = outflow_transaction.category_id
    return if category_id.nil? || inflow_transaction.locked?(:category_id)

    inflow_transaction.update!(category_id: category_id) unless inflow_transaction.category_id == category_id
  end

  private
    def link_changed?
      new_record? || will_save_change_to_inflow_transaction_id? ||
        will_save_change_to_outflow_transaction_id? || will_save_change_to_status?
    end

    def legs_can_be_linked
      # The legs may have been loaded before Refund.lock_legs, so a transfer
      # or a user's date edit that committed since then is read again.
      [ inflow_transaction, outflow_transaction ].compact.each do |txn|
        %i[transfer_as_inflow transfer_as_outflow entry].each { |name| txn.association(name).reset }
      end
      return errors.add(:base, :missing_transactions) unless refund_entry && purchase_entry

      if (reason = inflow_transaction.refund_link_blocker(as: :refund))
        errors.add(:inflow_transaction, reason)
      end

      if (reason = outflow_transaction.refund_link_blocker(as: :purchase))
        errors.add(:outflow_transaction, reason)
      end

      errors.add(:base, :same_family) unless refund_entry.account.family_id == purchase_entry.account.family_id
      errors.add(:base, :dated_before_purchase) if refund_entry.date < purchase_entry.date
    end

    # Pending suggestions on the same purchase don't count: only confirmed
    # refunds have taken money off it.
    def refund_fits_purchase
      return unless refund_entry && purchase_entry

      @cap_unverified = false
      amount = amount_in_purchase_currency
      remaining = outflow_transaction.refundable_remaining(excluding: self)

      if amount.nil? || remaining.nil?
        @cap_unverified = true
      elsif amount > remaining && refund_entry.currency == purchase_entry.currency
        if outflow_transaction.refunds_visible?(excluding: self)
          errors.add(:base, :exceeds_purchase, remaining: remaining.format)
        else
          errors.add(:base, :exceeds_purchase_hidden)
        end
      end
    end

    # A confirmed link makes its incoming side a refund, and it stays one
    # after an unlink (see Transaction::Refundable).
    def mark_inflow_as_refund
      inflow_transaction.update!(kind: "refund") unless inflow_transaction.refund?
    end

    # Reports and budgets are cached on Family#entries_cache_version, which
    # reads the entries' updated_at, so a link change must move it.
    def touch_entries
      ids = [ inflow_transaction_id, outflow_transaction_id, inflow_transaction_id_before_last_save, outflow_transaction_id_before_last_save ].compact.uniq
      Entry.where(entryable_type: "Transaction", entryable_id: ids).touch_all
    end
end
