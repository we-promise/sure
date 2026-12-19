# The purchases a user can link a refund to, for the refund dialog. Any
# outflow in an account the user can write to, dated on or before the refund,
# is listed; the ones that can't take this refund come back with the reason,
# so the dialog can show them disabled rather than leave the user wondering
# where their purchase went.
#
# With no query, likely matches come first: a purchase from the same merchant,
# or with the same name once bank noise is stripped, that is at least as large
# as the refund.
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
  # @param query [String, nil] text matched against name, notes and merchant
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
      results = transactions.map { |transaction| build_result(transaction) }
      ranked = query ? results : results.sort_by.with_index { |result, index| [ result.likely ? 0 : 1, index ] }
      ranked.first(LIMIT)
    end
  end

  def truncated?
    query.present? && results.size >= LIMIT
  end

  private
    def scope
      Transaction::Search.new(
        refund_entry.account.family,
        filters: { search: query, nature: "outflow", end_date: refund_entry.date.to_s },
        accessible_account_ids: writable_account_ids,
        # A split parent is listed with the reason it can't be picked.
        include_split_parents: true,
        search_merchant_names: true
      ).transactions_scope
        .merge(Entry.reverse_chronological)
        .includes({ entry: :account }, :category, :merchant, :transfer_as_inflow, :transfer_as_outflow)
    end

    def writable_account_ids
      refund_entry.account.family.accounts.writable_by(user).pluck(:id)
    end

    def build_result(transaction)
      Result.new(entry: transaction.entry, likely: likely?(transaction), blocker: blocker_for(transaction))
    end

    def blocker_for(transaction)
      transaction.refund_link_blocker(as: :purchase, split_parent: @split_parent_ids.include?(transaction.entry.id)) || (:smaller_than_refund if smaller_than_refund?(transaction.entry))
    end

    # Only compared in one currency; across currencies the link's own rules
    # convert at the refund's date and say how much is left.
    def smaller_than_refund?(entry)
      entry.currency == refund_entry.currency && entry.amount < refund_entry.amount.abs
    end

    def likely?(transaction)
      return false if smaller_than_refund?(transaction.entry)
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
