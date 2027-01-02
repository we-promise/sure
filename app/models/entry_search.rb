class EntrySearch
  include ActiveModel::Model
  include ActiveModel::Attributes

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
  attribute :tags, array: true
  attribute :merchants, array: true
  attribute :ai_status, array: true

  SEARCH_COLUMNS = %w[entries.name entries.notes].freeze
  # A plain decimal that fits entries.amount (numeric(19, 4)): no exponent, at most 4 decimals.
  PLAIN_AMOUNT = /\A[-+]?(?:\d{1,15}(?:\.\d{1,4})?|\.\d{1,4})\z/

  attr_reader :family

  # `family` is required to scope the category-name lookup in
  # Transaction::Search.apply_category_filter (see #1480) and the manual-account
  # subquery in apply_reconcile_status_filter; every other filter here works
  # without it.
  def initialize(filters = {}, family: nil)
    @family = family
    super(filters)
  end

  class << self
    # Matches the term literally ("%" and "_" included) in any of `columns`.
    def apply_search_filter(scope, search, columns: SEARCH_COLUMNS)
      return scope if search.blank?

      scope.where(columns.map { |column| "#{column} ILIKE :search" }.join(" OR "),
        search: "%#{ActiveRecord::Base.sanitize_sql_like(search)}%"
      )
    end

    def apply_date_filters(scope, start_date, end_date)
      return scope if start_date.blank? && end_date.blank?

      query = scope
      query = query.where("entries.date >= ?", start_date) if start_date.present?
      query = query.where("entries.date <= ?", end_date) if end_date.present?
      query
    end

    def apply_amount_filter(scope, amount, amount_operator)
      return scope if amount.blank? || amount_operator.blank?

      query = scope

      case amount_operator
      when "equal"
        # Leading zeros add nothing to the value, so they don't count toward its 15 integer digits.
        typed = amount.to_s.strip.sub(/\A([-+]?)0+(?=\d)/, '\1')
        return scope.none unless typed.match?(PLAIN_AMOUNT)

        # Match what the list shows: compare at the decimals typed, and at least to the cent.
        decimals = [ typed[/\.(\d+)\z/, 1].to_s.length, 2 ].max
        query = query.where("ROUND(ABS(entries.amount), ?) = ?", decimals, BigDecimal(typed).abs)
      when "less"
        query = query.where("ABS(entries.amount) < ?", amount.to_f.abs)
      when "greater"
        query = query.where("ABS(entries.amount) > ?", amount.to_f.abs)
      end

      query
    end

    def apply_accounts_filter(scope, accounts, account_ids)
      return scope if accounts.blank? && account_ids.blank?

      query = scope
      query = query.where(accounts: { name: accounts }) if accounts.present?
      query = query.where(accounts: { id: account_ids }) if account_ids.present?
      query
    end

    def apply_status_filter(scope, statuses)
      return scope unless statuses.present?
      return scope if statuses.uniq.sort == %w[confirmed pending] # Both selected = no filter

      # Source the pending check from Transaction::PENDING_CHECK_SQL (aliased to
      # "t") so every supported provider is covered.
      pending_condition = <<~SQL.squish
        entries.entryable_type = 'Transaction'
        AND EXISTS (
          SELECT 1 FROM transactions t
          WHERE t.id = entries.entryable_id
          AND (#{Transaction::PENDING_CHECK_SQL})
        )
      SQL

      confirmed_condition = <<~SQL.squish
        entries.entryable_type != 'Transaction'
        OR NOT EXISTS (
          SELECT 1 FROM transactions t
          WHERE t.id = entries.entryable_id
          AND (#{Transaction::PENDING_CHECK_SQL})
        )
      SQL

      case statuses.sort
      when [ "pending" ]
        scope.where(pending_condition)
      when [ "confirmed" ]
        scope.where(confirmed_condition)
      else
        scope
      end
    end

    def trades_of_security_named(scope, search)
      securities = Security.where("name ILIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(search)}%")
      scope.where(entryable_type: "Trade", entryable_id: Trade.where(security_id: securities).select(:id))
    end
  end

  def build_query(scope)
    query = scope.joins(:account)
    if search.present?
      query = self.class.apply_search_filter(query, search)
        .or(self.class.trades_of_security_named(query, search))
    end
    query = self.class.apply_date_filters(query, start_date, end_date)
    query = self.class.apply_amount_filter(query, amount, amount_operator)
    query = self.class.apply_accounts_filter(query, accounts, account_ids)
    query = self.class.apply_status_filter(query, status)

    if (Array(ai_status) & Transaction::Search::AI_STATUSES).present?
      matches = Transaction::Search.new(family, filters: { ai_status: ai_status, active_accounts_only: false })
      query = query.where(id: matches.transactions_scope.select("entries.id"))
    end

    if transaction_specific_filters?
      # Only Transaction entries have a category/merchant/type/tags, so this
      # join is skipped unless one of those filters is active. Reconciliation
      # is also limited to transactions: the badge, the filter and the
      # reconciliation indicator all treat it as a transaction concept. Most of
      # Transaction::Search's apply_* methods exclude non-Transaction entries
      # as a side effect of their own conditions, but apply_type_filter
      # doesn't when every type is selected (it's a no-op then) — so exclude
      # non-Transaction entries explicitly here instead of relying on that.
      query = query.joins("LEFT JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
      query = query.where(entries: { entryable_type: "Transaction" })
      query = Transaction::Search.apply_category_filter(query, categories, family)
      query = Transaction::Search.apply_type_filter(query, types)
      query = Transaction::Search.apply_reconcile_status_filter(query, reconcile_status, family)
      query = Transaction::Search.apply_merchant_filter(query, merchants)
      query = Transaction::Search.apply_tag_filter(query, tags)
    end

    query
  end

  private
    def transaction_specific_filters?
      categories.present? || types.present? || merchants.present? || tags.present? ||
        (Array(reconcile_status) & Entry.reconciled_statuses.keys).any?
    end
end
