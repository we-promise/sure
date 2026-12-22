# Refunds on a transaction. The `refund` kind says incoming money is spending
# given back, not income; it needs no purchase. A Refund link says which
# purchase the money came back for: the transaction is then the link's
# incoming side (inflow) or the purchase (outflow). A confirmed link gives its
# incoming side the kind, and unlinking leaves it.
module Transaction::Refundable
  extend ActiveSupport::Concern

  included do
    has_one :refund_as_inflow, class_name: "Refund", foreign_key: "inflow_transaction_id", inverse_of: :inflow_transaction, dependent: :destroy
    has_many :refunds_as_outflow, class_name: "Refund", foreign_key: "outflow_transaction_id", inverse_of: :outflow_transaction, dependent: :destroy

    # Leaves out every confirmed refund: its category is its purchase's.
    scope :excluding_confirmed_refunds, -> { where(Refund::NOT_CONFIRMED_REFUND_SQL) }

    # Leaves out the refunds a report covering `purchase_account_ids` counts
    # through their purchases (Refund.counted_links_sql), and the ones that give
    # nothing back yet: pending or dated after today. Any other refund stays in
    # and counts on its own row. Needs the entries joined.
    scope :excluding_refunds_given_back, ->(purchase_account_ids:) {
      where.not(Refund.counted_through_purchase_sql(refund: "transactions.id", covered: Refund.covered_by(purchase_account_ids)))
        .where("transactions.kind <> 'refund' OR entries.date <= ?", Date.current)
        .merge(Transaction.unscoped.where.not(kind: "refund").or(Transaction.unscoped.excluding_pending))
    }

    # A link to a transfer leg means nothing, so a sync or edit that turns
    # either side into one drops the link (see #release_refund_links!).
    after_save -> { release_refund_links!(reason: "became_transfer") }, if: -> { saved_change_to_kind? && transfer? }

    # A refund linked to its purchase stays a refund until it is unlinked.
    # The kind is kept without an error, so a sync that sends another kind
    # still saves.
    before_validation -> { self.kind = "refund" }, if: -> { will_save_change_to_kind? && kind_in_database == "refund" && !transfer? && linked_refund? }
    # Marking money as a refund answers a transfer suggestion nobody acted on.
    # Before the save, while both its legs are still standard.
    before_save :drop_untouched_transfer_suggestions, if: -> { persisted? && will_save_change_to_kind? && refund? }
    validate :refund_is_money_in, :refund_is_not_split, if: -> { will_save_change_to_kind? && refund? }

    # A confirmed refund carries its purchase's category (Refund#copy_purchase_category).
    # The purchase and its refunds are locked in id order before the
    # purchase's own update, the order Refund.lock_legs takes, so the copy
    # can't wait in a cycle with a refund's amount or date edit.
    before_save :lock_refunds_for_category_copy, if: -> { persisted? && will_save_change_to_category_id? }
    after_save :copy_category_to_refunds, if: :saved_change_to_category_id?

    # A linked refund's category is its purchase's, so no bank sync, rule or
    # categorizer replaces it. Refund#copy_purchase_category writes it directly.
    # Defined on the class, as Enrichable's own comes before this module's.
    private def ignored_enrichable_attributes
      refund? && linked_refund? ? super + [ :category_id, "category_id" ] : super
    end
  end

  # A confirmed refund's category is its purchase's, shown read-only, the way
  # a transfer's inflow leg shows its outflow's.
  def category_set_on_refunded_purchase?
    linked_refund?
  end

  # True for a refund with a confirmed link to its purchase. `refund?` (the
  # kind) is also true for a refund with no purchase.
  def linked_refund?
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
  # `split_parent:` saves a query per row to a caller that already knows.
  # The link dialog shows the same reasons on rows it can't offer.
  def refund_link_blocker(as:, split_parent: nil)
    return :missing_entry unless entry
    return :not_an_inflow if as == :refund && !entry.amount.negative?
    return :not_an_outflow if as == :purchase && !entry.amount.positive?
    # A transfer suggestion nobody acted on doesn't block: linking removes it.
    return :transfer if transfer? || (transfer.present? && !transfer.untouched_suggestion?)
    return :split_parent if split_parent.nil? ? entry.split_parent? : split_parent
    return :pending if pending?
    return :excluded if entry.excluded?

    nil
  end

  # This purchase's confirmed links with their refunds' entries, read afresh.
  def confirmed_refunds
    Refund.confirmed.where(outflow_transaction_id: id).includes(inflow_transaction: :entry)
  end

  # What confirmed refunds gave back, in this purchase's currency, each
  # converted at its own date. Nil when a refund's currency has no rate for
  # its date.
  # Read from the database rather than the association, which can hold an
  # unsaved link (the one being validated) or miss one made elsewhere.
  # `currency` lets an edit that changes the purchase's currency check against
  # the new one. `refunds` gives its confirmed links to a caller that loaded
  # them for many purchases at once.
  def refunded_amount(excluding: nil, currency: entry.currency, refunds: nil)
    refunds ||= confirmed_refunds
    refunds = refunds.reject { |refund| refund.id == excluding.id } if excluding&.persisted?

    refunds.to_a.sum(Money.new(0, currency)) do |refund|
      refund_entry = refund.refund_entry
      begin
        refund_entry.amount_money.abs.exchange_to(currency, date: refund_entry.date)
      rescue Money::ConversionError
        return nil
      end
    end
  end

  # True when confirmed refunds gave back more than the purchase cost: an
  # exchange rate, a sync or an edit after the link was made can cause it. The
  # UI warns.
  def over_refunded?
    refunded = refunded_amount
    refunded.present? && refunded > entry.amount_money
  end

  # Whether the current user can see the account of every confirmed refund of
  # this purchase, `excluding` aside. An error quotes the refunded total only
  # then. True with no user, as in a sync. `refunds` are the links a caller
  # works the total out from.
  def refunds_visible?(excluding: nil, refunds: confirmed_refunds)
    refunds = refunds.reject { |refund| refund.id == excluding.id } if excluding&.persisted?
    Refund.accounts_visible?(refunds.map { |refund| refund.refund_entry&.account_id })
  end

  # How much of this purchase is still open to refund. Nil when the refunded
  # total can't be converted.
  def refundable_remaining(excluding: nil, refunds: nil)
    refunded = refunded_amount(excluding: excluding, refunds: refunds)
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
  #
  # @yield [link] what a link gave back in this currency, for a caller that
  #   converted a whole page at once (Refund::VisibleLinks)
  def given_back(links)
    links.sum(Money.new(0, entry.currency)) do |link|
      (block_given? ? yield(link) : link.amount_in_purchase_currency) || (return nil)
    end
  end

  # What the purchase cost once `links` (by default its refunds that give
  # money back now) came back, for display: zero when they gave back more
  # (#over_refunded? then warns). Nil when a rate is missing.
  # The refund cap counts every confirmed refund instead (refundable_remaining).
  def net_cost(links = counted_refund_links, &converted)
    given = given_back(links, &converted)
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
  # stay linked, and money going out is no refund. Only a change of sign can
  # do that; the links are then read under the lock, as in
  # release_refund_links!. `before` and `amount` are the saving entry's
  # change, so a stale cached entry doesn't matter; a new entry (nil before)
  # has no links yet.
  def release_refunds_after_sign_change!(before, amount)
    return if before.nil? || amount.nil? || (before <=> 0) == (amount <=> 0)

    Refund.lock_legs(id)
    links = Refund.where(inflow_transaction_id: id).or(Refund.where(outflow_transaction_id: id)).to_a
    broken = links.any? { |link| link.inflow_transaction_id == id ? !amount.negative? : !amount.positive? }
    release_refund_links!(reason: "sign_changed") if broken
    # The kind is read under the lock too: a link another instance made set it
    # after this one was loaded.
    return if amount.negative? || self.class.where(id: id).pick(:kind) != "refund"

    reload unless refund?
    update!(kind: "standard")
  end

  private
    # Only a split's parts count in reports, so each part is marked instead.
    def refund_is_not_split
      errors.add(:kind, :refund_on_split) if entry&.persisted? && entry.split_parent?
    end

    def drop_untouched_transfer_suggestions
      dropped = Transfer.lock_pending_on(id).select(&:untouched_suggestion?).each(&:destroy!)
      %i[transfer_as_inflow transfer_as_outflow].each { |name| association(name).reset } if dropped.any?
    end

    def refund_is_money_in
      errors.add(:kind, :refund_not_money_in) if entry && !entry.amount.negative?
    end
end
