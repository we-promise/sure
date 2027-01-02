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
  # SQL: the `transactions` row is not a confirmed refund. A linked refund
  # carries its purchase's category, so it never counts as Uncategorized and
  # categorizers leave it alone.
  NOT_CONFIRMED_REFUND_SQL = "NOT EXISTS (SELECT 1 FROM refunds WHERE refunds.inflow_transaction_id = transactions.id AND refunds.status = 'confirmed')".freeze

  belongs_to :inflow_transaction, class_name: "Transaction", inverse_of: :refund_as_inflow
  belongs_to :outflow_transaction, class_name: "Transaction", inverse_of: :refunds_as_outflow

  enum :status, { pending: "pending", confirmed: "confirmed" }, validate: true

  # Only a confirmed link takes the refund: a pending suggestion gives way to
  # a link by hand (Refund.link! removes it before inserting).
  validates :inflow_transaction_id, uniqueness: { conditions: -> { confirmed } }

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

  # Set when a split moves the link to one of its purchase's parts. The refund
  # side was accepted when it was linked and the part has the purchase's date,
  # so only the part as a purchase and the cap are checked again: a link that
  # stays while its refund is excluded or pending must not block the split.
  attr_accessor :moving_to_part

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

    # Whether the current user may change transactions in all of these accounts,
    # as linking and unlinking by hand need. True with no user, as above.
    def accounts_writable?(account_ids)
      account_ids = account_ids.compact.uniq
      return true if account_ids.empty? || Current.user.nil?

      Account.writable_by(Current.user).where(id: account_ids).pluck(:id).uniq.size == account_ids.size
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

    # The pending suggestions `user` can answer: writes to both accounts.
    def suggestions_for(user)
      writable = Entry.where(entryable_type: "Transaction", account_id: Account.writable_by(user).select(:id)).select(:entryable_id)
      pending.where(inflow_transaction_id: writable).where(outflow_transaction_id: writable)
    end

    # Those for the refunds among `transaction_ids`, keyed by refund, with the
    # purchase loaded, for the list's "Refund?" pill.
    def suggestions_for_page(transaction_ids, user:)
      suggestions_for(user).where(inflow_transaction_id: transaction_ids)
        .includes(outflow_transaction: { entry: :account })
        .index_by(&:inflow_transaction_id)
    end

    # The confirmed links touching `transaction_ids`, with both sides loaded,
    # keyed by refund and by purchase, for a page of list rows
    # (RefundsHelper#refund_row_links).
    def for_page(transaction_ids)
      links = confirmed.where(inflow_transaction_id: transaction_ids)
        .or(confirmed.where(outflow_transaction_id: transaction_ids))
        .includes(inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account }).to_a
      [ links.index_by(&:inflow_transaction_id), links.group_by(&:outflow_transaction_id) ]
    end

    # Splits the refund into the part that fits what is left on the purchase
    # and the rest, and links the part that fits. The rest stays a refund of
    # its own, with no purchase until it is linked to another.
    #
    # @param amount [Money, nil] the part the user agreed to; refused when
    #   another part fits by now
    # @return [Entry] the rest
    # @raise [ActiveRecord::RecordInvalid] when nothing fits or the refund can't be split
    def link_fitting_part!(refund:, purchase:, amount: nil)
      transaction do
        # As in link!, for the original too: only its new part is linked, so a
        # suggestion on it would stay behind on the split.
        suggested_transfers = Transfer.lock_pending_on([ refund.id, purchase.id ])
        # A part of a split gets a sibling under the same parent, so the parent
        # is locked first, the order an edit of its split takes them.
        parent_id = refund.entry&.parent_entry&.entryable_id
        lock_legs(parent_id) if parent_id
        lock_legs(refund.id, purchase.id)
        suggested_transfers.select(&:untouched_suggestion?).each(&:destroy!)
        [ refund, purchase ].each(&:reload)
        # Only the new part is linked, so its checks never see what became of
        # the original meanwhile, such as a transfer it was matched to.
        reason = refund.refund_link_blocker(as: :refund)
        # Marked before the split, so the parts are refunds, and so is the
        # original they are made from again when the split is edited. Also
        # before the candidate is built: saving the refund would save it too.
        refund.update!(kind: "refund") unless reason
        candidate = new(inflow_transaction: refund, outflow_transaction: purchase, status: "confirmed")
        if reason
          candidate.errors.add(:inflow_transaction, reason)
          raise ActiveRecord::RecordInvalid, candidate
        end

        # With a refund the user can't see, the reason is the same whatever is
        # left: a different one would reveal whether anything is.
        fit = candidate.fitting_amount
        if amount && (fit ? fit != amount : purchase.refunds_visible? && purchase.refundable_remaining&.positive?)
          candidate.errors.add(:base, :fitting_part_changed)
          raise ActiveRecord::RecordInvalid, candidate
        end

        part, rest = refund.entry.split_off_refund_part(-fit.amount) if fit

        unless part
          candidate.errors.add(:base, :nothing_fits)
          raise ActiveRecord::RecordInvalid, candidate
        end

        link!(refund: part.transaction, purchase: purchase)
        rest
      end
    end

    # Links `refund` to `purchase` as a confirmed refund and gives the refund
    # the purchase's category.
    #
    # @param suggested_amount [Money, nil] the amount of the suggestion the user
    #   accepted without the dialog; refused when that suggestion is gone or
    #   either side has another amount by now
    # @return [Refund]
    # @raise [ActiveRecord::RecordInvalid] when the pair breaks a rule
    def link!(refund:, purchase:, suggested_amount: nil)
      transaction do
        # A link by hand replaces an untouched transfer suggestion on either
        # side. Locked before the legs, the order a transfer's confirm takes
        # them; one confirmed or added to is left, and refuses the link below.
        suggested_transfers = Transfer.lock_pending_on([ refund.id, purchase.id ])
        lock_legs(refund.id, purchase.id)
        suggested_transfers.select(&:untouched_suggestion?).each(&:destroy!)
        # Reloaded under the lock, so the checks see what committed meanwhile:
        # an amount, sign, date or kind another save changed.
        [ refund, purchase ].each(&:reload)
        if suggested_amount && !suggested?(refund, purchase, suggested_amount)
          changed = new(inflow_transaction: refund, outflow_transaction: purchase)
          changed.errors.add(:base, :suggestion_changed)
          raise ActiveRecord::RecordInvalid, changed
        end
        # Linking by hand replaces a suggestion for the refund.
        pending.where(inflow_transaction_id: refund.id).destroy_all
        refund.reload
        create!(inflow_transaction: refund, outflow_transaction: purchase, status: "confirmed").tap do |link|
          link.copy_purchase_category
          # Suggestions for the purchase that this link leaves no room for.
          pending.where(outflow_transaction_id: purchase.id).find_each { |other| other.destroy! unless other.confirmable? }
        end
      end
    end

    private
      # Whether the pair is still suggested, with `amount` on both sides, as
      # every suggestion has (Family::AutoRefundMatchable).
      def suggested?(refund, purchase, amount)
        pending.exists?(inflow_transaction_id: refund.id, outflow_transaction_id: purchase.id) &&
          [ refund, purchase ].all? { |side| side.entry.amount_money.abs == amount }
      end
  end

  # How much of this refund fits what is left on its purchase, in the refund's
  # currency, when that is more than nothing and less than the whole refund.
  # Nil otherwise, when a rate is missing, or when the user can't see every
  # other refund of the purchase (the figure would reveal their total). The
  # link dialog offers to link just this part (Refund.link_fitting_part!).
  def fitting_amount
    return unless refund_entry && purchase_entry

    # Read once for both, so a hidden refund linked in between is never in the figure.
    refunds = outflow_transaction.confirmed_refunds.to_a
    return unless outflow_transaction.refunds_visible?(excluding: self, refunds: refunds)

    remaining = outflow_transaction.refundable_remaining(excluding: self, refunds: refunds)
    amount = amount_in_purchase_currency
    return if remaining.nil? || amount.nil? || !remaining.positive? || amount <= remaining

    # Scaled by the refund-to-purchase rate the cap itself uses, so the part
    # converts back to no more than what's left. Rounded down to what the
    # amount column keeps too, as a cryptocurrency can have more decimals.
    currency = Money::Currency.new(refund_entry.currency)
    whole = refund_entry.amount.abs
    decimals = [ currency.default_precision, Entry.columns_hash["amount"].scale ].min
    fit = (whole * remaining.amount / amount.amount).floor(decimals)
    Money.new(fit, currency) if fit.positive? && fit < whole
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

  # Whether a pending suggestion would pass the link's rules if confirmed now.
  def confirmable?
    return false unless pending?

    self.status = "confirmed"
    valid?
  ensure
    self.status = "pending" if status_changed?
  end

  # "Not a refund": forgets the suggestion and remembers the pair, so it is
  # never suggested again. Raises RecordNotFound when another request removed
  # it first. Locks the sides before the link, the order a split takes them
  # (Entry::RefundedSplit#lock_split_refund_legs!).
  def reject!
    transaction do
      self.class.lock_legs(inflow_transaction_id, outflow_transaction_id)
      lock!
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

  # Whether this refund gives money back now, by the reports' rules: its entry
  # is not excluded, it has posted and its date has come. The link stays while
  # it doesn't.
  def gives_back?
    entry = refund_entry
    entry.present? && !entry.excluded? && !inflow_transaction.pending? && entry.date <= Date.current
  end

  # What the link would do, for the dialog's preview: what the refund gives
  # back in the purchase's currency, the purchase's net cost afterwards, and
  # whether the refunds would then come to more than the purchase, which the
  # cap allows only across currencies (Transaction#over_refunded?). Nil when a
  # rate is missing.
  Summary = Data.define(:given_back, :purchase_amount, :net_cost, :over_refunded)

  # Only the purchase's other refunds that give money back now count, and with
  # `visible_account_ids` only those in one of them, so the preview reveals
  # nothing from an account the user can't see.
  def summary(visible_account_ids: nil)
    return unless outflow_transaction

    given_back = amount_in_purchase_currency
    others = outflow_transaction.counted_refund_links(visible_account_ids:).reject { |link| link.id == id }
    already = outflow_transaction.given_back(others)
    return if given_back.nil? || already.nil?

    purchase_amount = purchase_entry.amount_money
    # A refund that gives nothing back yet (excluded, pending, dated after
    # today) leaves the net cost as it is, as the list shows it once linked.
    net_cost = purchase_amount - already - (gives_back? ? given_back : Money.new(0, purchase_amount.currency))
    over_refunded = net_cost.negative?
    net_cost = Money.new(0, purchase_amount.currency) if over_refunded
    Summary.new(given_back:, purchase_amount:, net_cost:, over_refunded:)
  end

  # Gives the refund the purchase's category, none included. A linked
  # refund's category is the purchase's and can't be edited
  # (Transaction#category_set_on_refunded_purchase?), so even a category
  # the user locked on it is replaced. It stays after an unlink.
  def copy_purchase_category
    # Read afresh: link! and confirm! hold the purchase's row lock, so a
    # category change that committed after the purchase was loaded is the
    # one copied.
    category_id = Transaction.where(id: outflow_transaction_id).pick(:category_id)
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

      if !moving_to_part && (reason = inflow_transaction.refund_link_blocker(as: :refund))
        errors.add(:inflow_transaction, reason)
      end

      if (reason = outflow_transaction.refund_link_blocker(as: :purchase))
        errors.add(:outflow_transaction, reason)
      end

      errors.add(:base, :same_family) unless refund_entry.account.family_id == purchase_entry.account.family_id
      errors.add(:base, :dated_before_purchase) if !moving_to_part && refund_entry.date < purchase_entry.date
    end

    # Pending suggestions on the same purchase don't count: only confirmed
    # refunds have taken money off it.
    def refund_fits_purchase
      return unless refund_entry && purchase_entry

      @cap_unverified = false
      amount = amount_in_purchase_currency
      refunds = outflow_transaction.confirmed_refunds.to_a
      same_currency = refund_entry.currency == purchase_entry.currency
      # Refused whatever is left: an answer that depended on it would let the
      # user work out a refund they can't see by trying amounts. One in another
      # currency is never refused, so its answer gives nothing away.
      if same_currency && !outflow_transaction.refunds_visible?(excluding: self, refunds: refunds)
        return errors.add(:base, :has_hidden_refund)
      end

      remaining = outflow_transaction.refundable_remaining(excluding: self, refunds: refunds)

      if amount.nil? || remaining.nil?
        @cap_unverified = true
      elsif amount > remaining && same_currency
        errors.add(:base, :exceeds_purchase, remaining: remaining.format)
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
