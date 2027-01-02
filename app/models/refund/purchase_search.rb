# The purchases a user can link a refund to, for the refund dialog: outflows
# in accounts the user can write to, dated on or before the refund.
#
# With no query, only purchases that can take the refund are suggested, likely
# matches first: a purchase from the same merchant, or with the same name once
# bank noise is stripped, with at least the refund left on it. A search also
# finds the ones that can't (a transfer, fully refunded, excluded, ...), with
# the reason, so the dialog shows them disabled rather than leave the user
# wondering where their purchase went.
class Refund::PurchaseSearch
  LIMIT = 25
  # How many recent purchases are ranked for likely matches before a query is typed.
  RECENT_POOL = 200

  Result = Data.define(:entry, :likely, :blocker) do
    def linkable? = blocker.nil?
  end

  attr_reader :refund, :user, :query

  # @param refund [Transaction] the inflow to link
  # @param user [User] limits purchases to accounts the user can write to
  # @param query [String, nil] text matched against name, notes, merchant and tags
  def initialize(refund:, user:, query: nil)
    @refund = refund
    @user = user
    @query = query.to_s.strip.presence
  end

  # @return [Array<Result>] at most LIMIT results, likely matches first
  def results
    @results ||= begin
      transactions = scope.limit(query ? LIMIT : RECENT_POOL).to_a
      @split_parent_ids = Entry.split_parent_ids_among(transactions.map { |transaction| transaction.entry.id })
      @remaining = remaining_by_purchase(transactions)
      results = transactions.map { |transaction| build_result(transaction) }
      # Before a query only purchases that can be picked are suggested; a
      # search still finds the others, with the reason they can't be.
      results = results.select(&:linkable?) unless query
      ranked = query ? results : results.sort_by.with_index { |result, index| [ result.likely ? 0 : 1, index ] }
      ranked.first(LIMIT)
    end
  end

  def truncated?
    query.present? && results.size >= LIMIT
  end

  private
    def scope
      scope = Transaction::Search.new(
        refund_entry.account.family,
        filters: { nature: "outflow", end_date: refund_entry.date.to_s },
        accessible_account_ids: writable_account_ids,
        # A split parent is listed with the reason it can't be picked.
        include_split_parents: true
      ).transactions_scope
        .merge(Entry.reverse_chronological)
        .includes({ entry: :account }, :category, :merchant, :tags, :transfer_as_inflow, :transfer_as_outflow)
      query ? matching(scope) : scope
    end

    # The query, taken literally, in the name, notes, merchant or a tag's
    # name. Tags are matched with EXISTS, so a purchase with two matching
    # tags is listed once.
    def matching(scope)
      scope.joins(Transaction::Search::MERCHANTS_JOIN).where(<<~SQL.squish, q: "%#{ActiveRecord::Base.sanitize_sql_like(query)}%")
        entries.name ILIKE :q OR entries.notes ILIKE :q OR merchants.name ILIKE :q OR EXISTS (
          SELECT 1 FROM taggings tg JOIN tags t ON t.id = tg.tag_id
          WHERE tg.taggable_type = 'Transaction' AND tg.taggable_id = transactions.id AND t.name ILIKE :q
        )
      SQL
    end

    def writable_account_ids
      refund_entry.account.family.accounts.writable_by(user).pluck(:id)
    end

    def build_result(transaction)
      Result.new(entry: transaction.entry, likely: likely?(transaction), blocker: blocker_for(transaction))
    end

    # A purchase smaller than the refund can still be chosen: the confirm step
    # offers to link the part of the refund that fits (Refund#fitting_amount).
    # One with nothing left under the cap can't take any of it.
    def blocker_for(transaction)
      transaction.refund_link_blocker(as: :purchase, split_parent: @split_parent_ids.include?(transaction.entry.id)) || (:fully_refunded if fully_refunded?(transaction))
    end

    # What's left to refund on each purchase that already has confirmed
    # refunds, under the cap the link checks (Transaction#refundable_remaining);
    # nil when a rate is missing. Purchases without refunds aren't looked up.
    # A refund in an account the user can't see is left out, so it changes
    # neither the ranking nor a label.
    def remaining_by_purchase(transactions)
      links = Refund.confirmed.where(outflow_transaction_id: transactions.map(&:id)).includes(inflow_transaction: :entry).to_a
      return {} if links.empty?

      visible = user.accessible_accounts.pluck(:id).to_set
      links = links.select { |link| visible.include?(link.refund_entry&.account_id) }.group_by(&:outflow_transaction_id)
      transactions.select { |transaction| links.key?(transaction.id) }
        .to_h { |transaction| [ transaction.id, transaction.refundable_remaining(refunds: links[transaction.id]) ] }
    end

    def fully_refunded?(transaction)
      remaining = @remaining[transaction.id]
      remaining.present? && !remaining.positive?
    end

    # Only compared in one currency, against what's left on the purchase. A
    # smaller purchase is not ranked as a likely match, since the whole refund
    # can't go to it.
    def smaller_than_refund?(transaction)
      left = @remaining.fetch(transaction.id) { transaction.entry.amount_money }
      left.present? && left.currency.iso_code == refund_entry.currency && left.amount < refund_entry.amount.abs
    end

    def likely?(transaction)
      return false if smaller_than_refund?(transaction)
      return true if refund.merchant_id.present? && transaction.merchant_id == refund.merchant_id

      name = normalized_name(transaction.entry)
      name.present? && refund_name.present? && (refund_name.start_with?(name) || name.start_with?(refund_name))
    end

    def refund_name
      @refund_name ||= normalized_name(refund_entry)
    end

    def normalized_name(entry)
      Transaction::LabelNormalizer.normalize(entry.name).name.downcase.squish
    end

    def refund_entry
      refund.entry
    end
end
