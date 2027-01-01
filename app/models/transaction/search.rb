class Transaction::Search
  include ActiveModel::Model
  include ActiveModel::Attributes

  # One string, so a merchant filter and a merchant-name search share one
  # join: ActiveRecord drops a repeated identical join.
  MERCHANTS_JOIN = "LEFT JOIN merchants ON merchants.id = transactions.merchant_id".freeze
  NATURE_CONDITIONS = { "inflow" => "entries.amount < 0", "outflow" => "entries.amount > 0" }.freeze

  class << self
    # Filter by category, supporting the synthetic "Uncategorized" bucket and
    # its budget-tracking exclusions. Shared with EntrySearch (see
    # https://github.com/we-promise/sure/issues/1480), so `query` need not be
    # rooted on Transaction: it only needs a `transactions` table already
    # joined in (EntrySearch adds that join explicitly before calling this).
    #
    # `family` scopes the category-name lookup so two families that each
    # named a category the same way don't cross-contaminate the parent-id
    # match. Required (rather than silently falling back to a global
    # Category.all scope) so a future caller that forgets to thread family
    # through fails loudly instead of resolving parent categories across
    # every family's data.
    def apply_category_filter(query, categories, family)
      return query unless categories.present?
      raise ArgumentError, "family is required to filter by category" if family.nil?

      include_uncategorized = categories.include?(Category::UNCATEGORIZED_FILTER_VALUE)
      real_categories = categories - [ Category::UNCATEGORIZED_FILTER_VALUE ]

      parent_category_ids = family.categories.where(name: real_categories).pluck(:id)

      # The Uncategorized bucket answers "which rows have no category", so it
      # excludes only the kinds that have nothing to categorize — the paired
      # legs of a Transfer. Shared with Entry.uncategorized_transactions so
      # this list, the uncategorized badge count and the Quick Categorize
      # wizard can't drift apart. https://github.com/we-promise/sure/issues/2592
      #
      # For a non-Transaction entry (Valuation, Trade) `transactions.kind` is
      # NULL (no joined transaction row), so `NOT IN (...)` evaluates to NULL
      # and the row is excluded — no separate entryable_type guard needed.
      uncategorized_condition = "categories.id IS NULL AND transactions.kind NOT IN (?)"
      uncategorized_excluded_kinds = Transaction::UNCATEGORIZED_EXCLUDED_KINDS

      query = query.joins("LEFT JOIN categories ON categories.id = transactions.category_id")

      if parent_category_ids.empty?
        if include_uncategorized
          query.where(
            "categories.name IN (?) OR (#{uncategorized_condition})",
            real_categories.presence || [], uncategorized_excluded_kinds
          )
        else
          query.where(categories: { name: real_categories })
        end
      else
        if include_uncategorized
          query.where(
            "categories.name IN (?) OR categories.parent_id IN (?) OR (#{uncategorized_condition})",
            real_categories, parent_category_ids, uncategorized_excluded_kinds
          )
        else
          query.where(
            "categories.name IN (?) OR categories.parent_id IN (?)",
            real_categories, parent_category_ids
          )
        end
      end
    end

    # Filter by type (expense, income, or transfer). Table-qualified so it
    # works whether `query`'s own model is Transaction or (via EntrySearch) Entry.
    def apply_type_filter(query, types)
      return query unless types.present?
      return query if types.sort == [ "expense", "income", "transfer" ]

      case types.sort
      when [ "transfer" ]
        query.where(transactions: { kind: Transaction::TRANSFER_KINDS })
      when [ "expense" ]
        query.where("entries.amount >= 0").where.not(transactions: { kind: Transaction::TRANSFER_KINDS })
      when [ "income" ]
        query.where("entries.amount < 0").where.not(transactions: { kind: Transaction::TRANSFER_KINDS })
      when [ "expense", "transfer" ]
        query.where("entries.amount >= 0 OR transactions.kind IN (?)", Transaction::TRANSFER_KINDS)
      when [ "income", "transfer" ]
        query.where("entries.amount < 0 OR transactions.kind IN (?)", Transaction::TRANSFER_KINDS)
      when [ "expense", "income" ]
        query.where.not(transactions: { kind: Transaction::TRANSFER_KINDS })
      else
        query
      end
    end

    # Filter by merchant name, supporting the synthetic "No merchant" bucket.
    def apply_merchant_filter(query, merchants)
      return query unless merchants.present?

      include_no_merchant = merchants.include?(Merchant::NO_MERCHANT_FILTER_VALUE)
      real_merchants = merchants - [ Merchant::NO_MERCHANT_FILTER_VALUE ]

      query = query.joins(MERCHANTS_JOIN)

      if include_no_merchant
        # entries.entryable_type guards this branch specifically: without it,
        # a non-Transaction entry (no joined transaction row, so
        # merchants.id is also NULL) would satisfy "merchants.id IS NULL" and
        # wrongly show up under "No merchant" once EntrySearch reuses this.
        query.where(
          "(merchants.name IN (?) OR merchants.id IS NULL) AND entries.entryable_type = 'Transaction'",
          real_merchants
        )
      else
        query.where(merchants: { name: real_merchants })
      end
    end

    # Filter by tag name, matching any transaction that carries at least one
    # of the given tags (or, via the synthetic "Untagged" bucket, none at all).
    def apply_tag_filter(query, tags)
      return query unless tags.present?

      include_untagged = tags.include?(Tag::UNTAGGED_FILTER_VALUE)
      real_tags = tags - [ Tag::UNTAGGED_FILTER_VALUE ]

      # Use a subquery instead of an INNER/LEFT JOIN: `.joins(:tags)` fans out to
      # one row per matching tag, so a transaction tagged with two of the
      # filtered tags produces two rows and double-counts in the summary
      # box (COUNT / SUM) even though the list renders it once. A top-level
      # `.distinct` doesn't work either, since PostgreSQL rejects DISTINCT
      # combined with reverse_chronological's CASE-expression ORDER BY unless
      # that expression is also in the select list (PG::InvalidColumnReference).
      # `query` is already scoped to the current family, so the subquery
      # inherits that scoping too.
      # See https://github.com/we-promise/sure/issues/3174
      tagging_join = "LEFT JOIN taggings ON taggings.taggable_id = transactions.id AND taggings.taggable_type = 'Transaction'"
      tags_join = "LEFT JOIN tags ON tags.id = taggings.tag_id"

      matching_ids = if include_untagged
        # Same entryable_type guard as the merchant filter above: a
        # non-Transaction entry has no taggings row either, so tags.id is
        # NULL and would otherwise match "Untagged".
        query.joins(tagging_join).joins(tags_join)
          .where("(tags.name IN (?) OR tags.id IS NULL) AND entries.entryable_type = 'Transaction'", real_tags)
          .distinct.select(:id)
      else
        query.joins(tagging_join).joins(tags_join).where(tags: { name: real_tags }).distinct.select(:id)
      end
      query.where(id: matching_ids)
    end

    # Filters by the manual reconciled_status enum (see Entry#reconciled_status).
    # Scoped to manual accounts — every entry defaults to "unreconciled"
    # regardless of account type, but the UI/update paths only ever
    # show/change this for accounts with no live bank sync. Without this
    # scope, selecting "Unreconciled" would also match every synced
    # transaction in the family.
    #
    # Unlike apply_status_filter (bank-sync pending/confirmed), this is a
    # user-controlled flag, so any subset of the three values is meaningful —
    # there's no "all selected = no filter" shortcut.
    #
    # Shared with EntrySearch (the account activity page), so `query` need not
    # be rooted on Transaction. `family` scopes the manual-account subquery.
    def apply_reconcile_status_filter(query, reconcile_statuses, family)
      valid_statuses = Array(reconcile_statuses) & Entry.reconciled_statuses.keys
      return query if valid_statuses.empty?
      raise ArgumentError, "family is required to filter by reconcile status" if family.nil?

      # Subquery rather than pluck(:id) — avoids loading every manual
      # account id into Ruby, consistent with the writable-accounts scoping
      # in Transactions::BulkUpdatesController#create.
      query.where(entries: { account_id: family.accounts.manual.select(:id), reconciled_status: valid_statuses })
    end
  end
  # Automatic-categorization provenance filter values (used by the view)
  AI_STATUSES = %w[current history].freeze
  # An automatic category enrichment that is still the transaction's category.
  CURRENT_AUTO_CATEGORY_SQL = "de.value = to_jsonb(transactions.category_id::text) AND #{Transaction::UNSUPERSEDED_ENRICHMENT_SQL}".freeze

  ATTACHMENT_STATUSES = %w[with without].freeze

  attribute :search, :string
  attribute :amount, :string
  attribute :amount_operator, :string
  attribute :types, array: true
  attribute :status, array: true
  attribute :reconcile_status, array: true
  attribute :accounts, array: true
  attribute :account_ids, array: true
  attribute :start_date, :string
  attribute :end_date, :string
  attribute :categories, array: true
  attribute :merchants, array: true
  attribute :tags, array: true
  attribute :ai_status, array: true
  attribute :attachment_status, array: true
  attribute :active_accounts_only, :boolean, default: true

  # Filters the web list leaves at their defaults; the API sets them.
  attribute :excluded, :boolean
  # Exact ids. In category_ids, merchant_ids and tag_ids nil is no filter and
  # an empty list matches nothing. The API's account list goes into the web
  # form's account_ids above, where an empty list is no filter too; the API's
  # list reader never returns []. A single id and its list (account_id with
  # account_ids, category_id with category_ids...) must both match.
  attribute :account_id, :string
  attribute :category_id, :string
  attribute :merchant_id, :string
  attribute :category_ids # an Array; ActiveModel ignores `array: true`
  attribute :merchant_ids # an Array
  attribute :tag_ids # an Array
  # Signed and inclusive.
  attribute :min_amount, :decimal
  attribute :max_amount, :decimal
  # inflow (amount < 0) or outflow (amount > 0), transfers included, unlike `types`.
  attribute :nature, :string

  attr_reader :family, :accessible_account_ids, :budget, :include_split_parents, :search_merchant_names, :user

  # Permits and cleans the `q` params of a transaction list request. Shared by
  # the list itself and "mark all as read", so both always see the same filters.
  def self.clean_filters(q_params)
    return {} unless q_params.is_a?(ActionController::Parameters)

    cleaned = q_params
                .permit(
                  :start_date, :end_date, :search, :amount,
                  :amount_operator, :active_accounts_only, :budget_id,
                  accounts: [], account_ids: [],
                  categories: [], merchants: [], types: [], tags: [], status: [], ai_status: [],
                  attachment_status: [], reconcile_status: []
                )
                .to_h
                .compact_blank

    cleaned.delete(:amount_operator) unless cleaned[:amount].present?

    if cleaned[:ai_status]
      cleaned[:ai_status] &= AI_STATUSES
      cleaned.delete(:ai_status) if cleaned[:ai_status].empty?
    end

    if cleaned[:attachment_status]
      cleaned[:attachment_status] &= ATTACHMENT_STATUSES
      cleaned.delete(:attachment_status) if cleaned[:attachment_status].empty?
    end

    cleaned
  end

  # The keywords are the caller's options, kept out of `filters` because
  # callers pass user input there.
  # `budget`, when given, keeps the rows its drill-down counts
  # (Budget#reportable_transactions): the caller has checked it is viewable and
  # set its current_user.
  # `include_split_parents` lists split parents next to their children; the
  # web list never does. `search_merchant_names` makes `search` match the
  # merchant name too. `user` is only needed for the per-user "unread" status
  # filter.
  def initialize(family, filters: {}, accessible_account_ids: nil, budget: nil, include_split_parents: false, search_merchant_names: false, user: nil)
    @family = family
    @accessible_account_ids = accessible_account_ids
    @budget = budget
    @include_split_parents = include_split_parents
    @search_merchant_names = search_merchant_names
    @user = user
    super(filters)
  end

  # Get the filtered transactions scope based on all applied filters
  def transactions_scope
    @transactions_scope ||= begin
      # This already joins entries + accounts. To avoid expensive double-joins, don't join them again (causes full table scan)
      query = family.transactions
      query = query.merge(Entry.excluding_split_parents) unless include_split_parents

      # Scope to accessible accounts when provided (including an empty array, which should yield no results)
      query = query.where(entries: { account_id: accessible_account_ids }) unless accessible_account_ids.nil?

      query = apply_active_accounts_filter(query, active_accounts_only)
      query = self.class.apply_category_filter(query, categories, family)
      query = self.class.apply_type_filter(query, types)
      query = apply_status_filter(query, status)
      query = apply_unread_filter(query)
      query = self.class.apply_reconcile_status_filter(query, reconcile_status, family)
      query = self.class.apply_merchant_filter(query, merchants)
      query = self.class.apply_tag_filter(query, tags)
      query = apply_ai_status_filter(query, ai_status)
      query = apply_attachment_status_filter(query, attachment_status)
      query = apply_search_filter(query)
      query = EntrySearch.apply_date_filters(query, start_date, end_date)
      query = EntrySearch.apply_amount_filter(query, amount, amount_operator)
      query = EntrySearch.apply_accounts_filter(query, accounts, account_ids)
      query = apply_id_filters(query)
      query = apply_signed_amount_filters(query)
      query = query.where(entries: { excluded: }) unless excluded.nil?
      query = query.where(NATURE_CONDITIONS.fetch(nature)) if NATURE_CONDITIONS.key?(nature)
      query = query.where(id: budget.reportable_transactions.select(:id)) if budget

      query
    end
  end

  # Compute totals for the specific search, excluding tax-advantaged accounts
  def totals
    @totals ||= begin
      # v3: bumped because the Uncategorized filter's exclusion set changed
      # (see #2592) -- without a version bump, a totals entry cached under the
      # old logic would keep being served (same cache_key_base) after
      # deploy, disagreeing with the (uncached) transactions_scope list
      # until entries_cache_version next changes for that family.
      #
      # The unread filter depends on the user's read state, which changes on
      # every list render, so those totals are always recomputed.
      #
      # Their entries are still written, so they get their own per-user key and
      # can never be served to a search without the unread filter.
      # v4: Totals gained excluded_scheduled_count.
      # v5: bumped because the sums now leave excluded entries out and Totals
      # gained transfer_count and expense_count. A v4 entry written under the
      # old logic (or by the merged-in branch) must not be loaded into the
      # new Totals: the field sets differ, and a size mismatch makes
      # Marshal.load raise a TypeError that the cache store does not rescue.
      totals_cache_key = "transaction_search_totals/v5/#{ExchangeRate::CONVERSION_CACHE_VERSION}/#{cache_key_base}"
      totals_cache_key += "/unread/#{user.id}" if unread_filter?
      Rails.cache.fetch(totals_cache_key, force: unread_filter?) do
        # The list still shows scheduled entries, so count how many the totals
        # left out -- the summary uses it to say how many of the listed rows
        # are scheduled. (Tax-advantaged accounts also stay out of the money
        # figures; this count deliberately ignores that.)
        excluded_scheduled_count = look_ahead? ? 0 : transactions_scope.where("entries.date > ?", Date.current).count
        scope = totals_scope

        # Left out, not counted at 1, when the currency has no rate.
        rate = ExchangeRate.rate_sql(
          from: "entries.currency",
          to: ActiveRecord::Base.connection.quote(family.currency),
          on: "entries.date"
        )

        # The list shows excluded entries; the sums leave them out, as the
        # reports do. The counts ignore the excluded flag
        # (so an excluded row still counts), but are taken after the scheduled
        # and tax-advantaged exclusions above. transfer_count lets the summary
        # tell a transfer-only result set from one whose sums are all zero
        # because its entries are excluded, and expense_count counts the rows
        # the expense sum covers, leaving out a row with no rate, so a
        # per-purchase average divides by purchases rather than listed rows.
        result = scope
                  .select(
                    ActiveRecord::Base.sanitize_sql_array([
                      "COALESCE(SUM(CASE WHEN entries.amount >= 0 AND transactions.kind NOT IN (?) AND entries.excluded = false THEN ABS(entries.amount * #{rate}) ELSE 0 END), 0) as expense_total",
                      Transaction::TRANSFER_KINDS
                    ]),
                    ActiveRecord::Base.sanitize_sql_array([
                      "COUNT(CASE WHEN entries.amount >= 0 AND transactions.kind NOT IN (?) AND entries.excluded = false AND #{rate} IS NOT NULL THEN entries.id END) as expense_count",
                      Transaction::TRANSFER_KINDS
                    ]),
                    ActiveRecord::Base.sanitize_sql_array([
                      "COALESCE(SUM(CASE WHEN entries.amount < 0 AND transactions.kind NOT IN (?) AND entries.excluded = false THEN ABS(entries.amount * #{rate}) ELSE 0 END), 0) as income_total",
                      Transaction::TRANSFER_KINDS
                    ]),
                    ActiveRecord::Base.sanitize_sql_array([
                      "COALESCE(SUM(CASE WHEN entries.amount < 0 AND transactions.kind IN (?) AND entries.excluded = false THEN ABS(entries.amount * #{rate}) ELSE 0 END), 0) as transfer_inflow_total",
                      Transaction::TRANSFER_KINDS
                    ]),
                    ActiveRecord::Base.sanitize_sql_array([
                      "COALESCE(SUM(CASE WHEN entries.amount >= 0 AND transactions.kind IN (?) AND entries.excluded = false THEN ABS(entries.amount * #{rate}) ELSE 0 END), 0) as transfer_outflow_total",
                      Transaction::TRANSFER_KINDS
                    ]),
                    ActiveRecord::Base.sanitize_sql_array([
                      "COUNT(CASE WHEN transactions.kind IN (?) THEN entries.id END) as transfer_count",
                      Transaction::TRANSFER_KINDS
                    ]),
                    "COUNT(entries.id) as transactions_count"
                  )
                  .take

        Totals.new(
          count: result&.transactions_count.to_i,
          excluded_scheduled_count: excluded_scheduled_count,
          transfer_count: result&.transfer_count.to_i,
          expense_count: result&.expense_count.to_i,
          income_money: Money.new((result&.income_total || 0), family.currency),
          expense_money: Money.new((result&.expense_total || 0), family.currency),
          transfer_inflow_money: Money.new((result&.transfer_inflow_total || 0), family.currency),
          transfer_outflow_money: Money.new((result&.transfer_outflow_total || 0), family.currency)
        )
      end
    end
  end

  # Currencies of the rows the income and expense sums cover, with or without a
  # rate. Transfers and excluded rows are listed, but add to neither sum.
  def totaled_currencies
    totals_scope
      .where(entries: { excluded: false })
      .where.not(kind: Transaction::TRANSFER_KINDS)
      .where.not(entries: { amount: 0 })
      .distinct.pluck("entries.currency")
  end

  # Generate cache key based on search filters and family state
  def cache_key_base
    [
      family.id,
      family.currency,
      Digest::SHA256.hexdigest(attributes.sort.to_h.to_json), # cached by filters
      family.entries_cache_version,
      ExchangeRate.updated_at_version, # a rate stored later can complete the totals
      Digest::SHA256.hexdigest(family.tax_advantaged_account_ids.sort.to_json), # stable across processes
      accessible_account_ids ? Digest::SHA256.hexdigest(accessible_account_ids.sort.to_json) : "all",
      budget_cache_key,
      include_split_parents,
      search_merchant_names,
      Date.current # totals exclude scheduled entries as of "today" -- must roll over daily
    ].join("/")
  end

  def unread_filter?
    user.present? && Array(status).include?("unread")
  end

  private
    Totals = Data.define(
      :count,
      :excluded_scheduled_count,
      :transfer_count,
      :expense_count,
      :income_money,
      :expense_money,
      :transfer_inflow_money,
      :transfer_outflow_money
    )

    # The listed rows `totals` covers.
    #
    # Scheduled (future-dated) entries stay out by default -- they haven't
    # happened yet, so they shouldn't count toward this period's income/expenses
    # (see Entry#scheduled?). An explicit end_date filter, or a start_date after
    # today, is a deliberate request to look ahead (e.g. "next 30 days",
    # "everything from next month"), so they stay in then. Tax-advantaged
    # accounts always stay out.
    def totals_scope
      scope = transactions_scope
      scope = scope.where("entries.date <= ?", Date.current) unless look_ahead?

      tax_advantaged_ids = family.tax_advantaged_account_ids
      scope = scope.where.not(accounts: { id: tax_advantaged_ids }) if tax_advantaged_ids.present?
      scope
    end

    # The budget's rows depend on the viewer: two members can see the same
    # shared account while only one counts it in their finances.
    def budget_cache_key
      return unless budget

      ids = budget.reporting_account_ids
      [ budget.id, ids ? Digest::SHA256.hexdigest(ids.sort.to_json) : "all" ].join(":")
    end

    def look_ahead?
      return true if end_date.present?

      start_date.present? && Date.parse(start_date.to_s) > Date.current
    rescue Date::Error
      false
    end

    def apply_search_filter(query)
      return EntrySearch.apply_search_filter(query, search) unless search_merchant_names && search.present?

      EntrySearch.apply_search_filter(query.joins(MERCHANTS_JOIN), search,
        columns: [ *EntrySearch::SEARCH_COLUMNS, "merchants.name" ])
    end

    def apply_id_filters(query)
      query = query.where(entries: { account_id: }) unless account_id.nil?
      query = query.where(category_id:) unless category_id.nil?
      query = query.where(merchant_id:) unless merchant_id.nil?
      query = query.where(category_id: category_ids) unless category_ids.nil?
      query = query.where(merchant_id: merchant_ids) unless merchant_ids.nil?
      query = query.with_any_tag(tag_ids) unless tag_ids.nil?
      query
    end

    def apply_signed_amount_filters(query)
      query = query.where("entries.amount >= ?", min_amount) unless min_amount.nil?
      query = query.where("entries.amount <= ?", max_amount) unless max_amount.nil?
      query
    end

    # Filter query to include only active accounts if requested
    def apply_active_accounts_filter(query, active_accounts_only_filter)
      if active_accounts_only_filter
        query.where(accounts: { status: [ "draft", "active" ] })
      else
        query
      end
    end


    # Filter by automatic-categorization provenance. Uses EXISTS so a
    # transaction with both an ai and a bayes enrichment row can't be
    # duplicated in the list or double-counted in totals (see #3174).
    def apply_ai_status_filter(query, statuses)
      wanted = Array(statuses) & AI_STATUSES
      return query if wanted.empty?

      case wanted.sort
      when [ "current" ]
        query.where(auto_enrichment_exists_sql(CURRENT_AUTO_CATEGORY_SQL), sources: Transaction::AUTO_CATEGORY_SOURCES)
      when [ "history" ]
        query
          .where(auto_enrichment_exists_sql, sources: Transaction::AUTO_CATEGORY_SOURCES)
          .where.not(auto_enrichment_exists_sql(CURRENT_AUTO_CATEGORY_SQL), sources: Transaction::AUTO_CATEGORY_SOURCES)
      else
        query.where(auto_enrichment_exists_sql, sources: Transaction::AUTO_CATEGORY_SOURCES)
      end
    end

    # Correlated EXISTS predicate over the transaction's automatic category
    # enrichments. to_jsonb(NULL::text) is NULL, so an uncategorized
    # transaction never satisfies the "matches current category" variant.
    def auto_enrichment_exists_sql(extra_condition = nil)
      sql = "EXISTS (SELECT 1 FROM data_enrichments de WHERE de.enrichable_type = 'Transaction' AND de.enrichable_id = transactions.id AND de.attribute_name = 'category_id' AND de.source IN (:sources)"
      sql += " AND #{extra_condition}" if extra_condition
      sql + ")"
    end

    # EXISTS, not a join: several files on one transaction would duplicate
    # it in the list and double-count it in totals.
    def apply_attachment_status_filter(query, statuses)
      wanted = Array(statuses) & ATTACHMENT_STATUSES
      return query unless wanted.one?

      # Splitting leaves files on the hidden parent, so a split child counts
      # as attached when its parent is.
      attached_sql = <<~SQL.squish
        EXISTS (
          SELECT 1 FROM active_storage_attachments asa
          WHERE asa.record_type = 'Transaction'
            AND asa.name = 'attachments'
            AND asa.record_id IN (
              transactions.id,
              (SELECT pe.entryable_id FROM entries pe WHERE pe.id = entries.parent_entry_id)
            )
        )
      SQL

      wanted == [ "with" ] ? query.where(attached_sql) : query.where.not(attached_sql)
    end

    # Filter transactions by status (pending or confirmed). "unread" is a
    # separate per-user dimension, see apply_unread_filter.
    def apply_status_filter(query, statuses)
      statuses = Array(statuses) - [ "unread" ]
      return query unless statuses.present?
      return query if statuses.uniq.sort == [ "confirmed", "pending" ] # Both selected = no filter

      # Delegate to the model scopes so the provider list stays sourced from
      # Transaction::PENDING_PROVIDERS. Previously this method hardcoded only
      # simplefin/plaid/lunchflow, silently dropping enable_banking transactions.
      case statuses.sort
      when [ "pending" ]
        query.pending
      when [ "confirmed" ]
        query.excluding_pending
      else
        query
      end
    end

    def apply_unread_filter(query)
      return query unless unread_filter?

      query.merge(Entry.unread_by(user))
    end
end
