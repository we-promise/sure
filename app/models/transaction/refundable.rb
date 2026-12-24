# A transaction's side of a Refund: the incoming refund (inflow) or the
# purchase it refunds (outflow). See Refund.
module Transaction::Refundable
  extend ActiveSupport::Concern

  included do
    has_one :refund_as_inflow, class_name: "Refund", foreign_key: "inflow_transaction_id", inverse_of: :inflow_transaction, dependent: :destroy
    has_many :refunds_as_outflow, class_name: "Refund", foreign_key: "outflow_transaction_id", inverse_of: :outflow_transaction, dependent: :destroy

    # Leaves out every confirmed refund: its category is its purchase's.
    scope :excluding_confirmed_refunds, -> { where.not(id: Refund.confirmed.select(:inflow_transaction_id)) }

    # Reports count a confirmed refund through its purchase, never on its own,
    # so this leaves out the refunds that give money back, as
    # Refund.refunded_totals counts them. A pending or future-dated refund
    # stays in, as it would unlinked, and so does the refund of a purchase
    # outside `purchase_account_ids` (the accounts the report covers).
    scope :excluding_refunds_given_back, ->(purchase_account_ids:) {
      purchases = Entry.where(entryable_type: "Transaction", account_id: purchase_account_ids).select(:entryable_id)
      links = Refund.confirmed.where(outflow_transaction_id: purchases)
        .joins(inflow_transaction: :entry)
        .where(entries: { date: ..Date.current })
        .where(Transaction.not_pending_sql("transactions"))
      where.not(id: links.select(:inflow_transaction_id))
    }

    # A link to a transfer leg means nothing, so a sync or edit that turns
    # either side into one drops the link (see #release_refund_links!).
    after_save -> { release_refund_links!(reason: "became_transfer") }, if: -> { saved_change_to_kind? && transfer? }

    # A confirmed refund carries its purchase's category (Refund#copy_purchase_category).
    # The purchase and its refunds are locked in id order before the
    # purchase's own update, the order Refund.lock_legs takes, so the copy
    # can't wait in a cycle with a refund's amount or date edit.
    before_save :lock_refunds_for_category_copy, if: -> { persisted? && will_save_change_to_category_id? }
    after_save :copy_category_to_refunds, if: :saved_change_to_category_id?
  end

  # A confirmed refund's category is its purchase's, shown read-only, the way
  # a transfer's inflow leg shows its outflow's.
  def category_set_on_refunded_purchase?
    refund?
  end

  # True for a confirmed refund of a purchase.
  def refund?
    refund_as_inflow&.confirmed? || false
  end

  # True when this transaction is either side of a confirmed refund link. A
  # pending suggestion blocks nothing: splitting the transaction, making it a
  # transfer or linking it by hand removes the suggestion instead
  # (#drop_refund_suggestions!).
  def refund_linked?
    refund_as_inflow&.confirmed? || refunds_as_outflow.any?(&:confirmed?)
  end

  # Removes the pending refund suggestions on either side of this transaction.
  def drop_refund_suggestions!
    Refund.pending.where(inflow_transaction_id: id).or(Refund.pending.where(outflow_transaction_id: id)).destroy_all
  end

  # True for a purchase with at least one confirmed refund.
  def refunded?
    refunds_as_outflow.any?(&:confirmed?)
  end

  # Why this transaction can't be one side of a refund link, or nil when it
  # can. `as:` is :refund for the incoming side, :purchase for the outgoing.
  # The link dialog shows the same reasons on rows it can't offer.
  def refund_link_blocker(as:)
    return :missing_entry unless entry
    return :not_an_inflow if as == :refund && !entry.amount.negative?
    return :not_an_outflow if as == :purchase && !entry.amount.positive?
    # A transfer suggestion nobody acted on doesn't block: linking removes it.
    return :transfer if transfer? || (transfer.present? && !transfer.untouched_suggestion?)
    return :split_parent if entry.split_parent?
    return :pending if pending?
    return :excluded if entry.excluded?

    nil
  end

  # What confirmed refunds gave back, in this purchase's currency, each
  # converted at its own date. Nil when a refund's currency has no rate for
  # its date.
  # Read from the database rather than the association, which can hold an
  # unsaved link (the one being validated) or miss one made elsewhere.
  # `currency` lets an edit that changes the purchase's currency check against
  # the new one.
  def refunded_amount(excluding: nil, currency: entry.currency)
    refunds = Refund.confirmed.where(outflow_transaction_id: id).includes(inflow_transaction: :entry)
    refunds = refunds.where.not(id: excluding.id) if excluding&.persisted?

    refunds.to_a.sum(Money.new(0, currency)) do |refund|
      refund_entry = refund.refund_entry
      begin
        refund_entry.amount_money.abs.exchange_to(currency, date: refund_entry.date)
      rescue Money::ConversionError
        return nil
      end
    end
  end

  # True when confirmed refunds gave back more than the purchase cost, which
  # only exchange rates can cause. Reports still never count it below zero.
  def over_refunded?
    refunded = refunded_amount
    refunded.present? && refunded > entry.amount_money
  end

  # Whether the current user can see the account of every confirmed refund of
  # this purchase, `excluding` aside. An error quotes the refunded total only
  # then. True with no user, as in a sync.
  def refunds_visible?(excluding: nil)
    links = Refund.confirmed.where(outflow_transaction_id: id)
    links = links.where.not(id: excluding.id) if excluding&.persisted?
    Refund.accounts_visible?(links.joins(inflow_transaction: :entry).pluck("entries.account_id"))
  end

  # How much of this purchase is still open to refund. Nil when the refunded
  # total can't be converted.
  def refundable_remaining(excluding: nil)
    refunded = refunded_amount(excluding: excluding)
    return if refunded.nil?

    remaining = entry.amount_money - refunded
    remaining.negative? ? Money.new(0, entry.currency) : remaining
  end

  # This purchase's confirmed refunds that give money back now
  # (Refund#gives_back?), as the list and drawer count them. With
  # `visible_account_ids`, only refunds in one of those accounts.
  def counted_refund_links(visible_account_ids: nil)
    links = Refund.confirmed.where(outflow_transaction_id: id).includes(inflow_transaction: { entry: :account }).to_a
    links = links.select { |link| visible_account_ids.include?(link.refund_entry&.account_id) } if visible_account_ids
    links.select(&:gives_back?)
  end

  # What `links` gave back, in this purchase's currency, each refund at its
  # own date. Nil when a rate is missing.
  def given_back(links)
    links.sum(Money.new(0, entry.currency)) do |link|
      link.amount_in_purchase_currency || (return nil)
    end
  end

  # What the purchase cost once `links` (by default its refunds that give
  # money back now) came back, never below zero. Nil when a rate is missing.
  # The refund cap counts every confirmed refund instead (refundable_remaining).
  def net_cost(links = counted_refund_links)
    given = given_back(links)
    return if given.nil?

    net = entry.amount_money - given
    net.negative? ? Money.new(0, entry.currency) : net
  end

  def lock_refunds_for_category_copy
    refund_ids = Refund.confirmed.where(outflow_transaction_id: id).pluck(:inflow_transaction_id)
    Refund.lock_legs(id, *refund_ids) if refund_ids.any?
  end

  # Locks the links first, so a refund unlinked (and maybe linked elsewhere)
  # in the meantime is skipped rather than given this purchase's category.
  def copy_category_to_refunds
    Refund.confirmed.where(outflow_transaction_id: id).order(:id).lock.includes(:inflow_transaction).each(&:copy_purchase_category)
  end

  # Drops every refund link on this transaction and records why, for
  # support. Used when a sync or edit leaves a link without meaning (a sign
  # flip, the transaction becoming a transfer). Amount and date changes that
  # keep both sides valid keep the link.
  # Locks this transaction first, the row Refund.lock_legs takes, so a link
  # being made at the same time commits before the links are read here and
  # goes too. The links are read from the database: one made by another
  # instance isn't in the cached associations.
  def release_refund_links!(reason:)
    Refund.lock_legs(id)
    links = Refund.where(inflow_transaction_id: id).or(Refund.where(outflow_transaction_id: id)).order(:id).to_a
    return if links.empty?

    links.each do |link|
      link.destroy!
      DebugLogEntry.capture(
        category: "refunds",
        level: "warn",
        message: "Refund link removed: #{reason.to_s.humanize(capitalize: false)}",
        source: self.class.name,
        account: entry&.account,
        metadata: {
          refund_id: link.id,
          refund_transaction_id: link.inflow_transaction_id,
          purchase_transaction_id: link.outflow_transaction_id,
          reason: reason
        }
      )
    end

    association(:refund_as_inflow).reset
    association(:refunds_as_outflow).reset
  end

  # Called after this transaction's entry amount changed. A refund that
  # stopped being money in, or a purchase that stopped being money out, can't
  # stay linked. Only a change of sign can do that; the links are then read
  # under the lock, as in release_refund_links!. `before` and `amount` are the
  # saving entry's change, so a stale cached entry doesn't matter; a new entry
  # (nil before) has no links yet.
  def release_refund_links_after_sign_change!(before, amount)
    return if before.nil? || amount.nil? || (before <=> 0) == (amount <=> 0)

    Refund.lock_legs(id)
    links = Refund.where(inflow_transaction_id: id).or(Refund.where(outflow_transaction_id: id)).to_a
    broken = links.any? { |link| link.inflow_transaction_id == id ? !amount.negative? : !amount.positive? }
    release_refund_links!(reason: "sign_changed") if broken
  end
end
