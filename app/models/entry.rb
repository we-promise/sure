class Entry < ApplicationRecord
  include Monetizable, Enrichable, RefundedSplit

  TRUTHY_VALUES = [ true, "true", "1", 1 ].freeze
  private_constant :TRUTHY_VALUES

  # Attributes that only describe an entry. Balance materialization and
  # transfer matching never read them, so an edit limited to them doesn't need
  # an account sync. Reports and budgets pick such edits up through
  # Family#entries_cache_version, which the save itself bumps.
  DESCRIPTIVE_ATTRIBUTES = %w[name notes updated_at].freeze
  DESCRIPTIVE_TRANSACTION_ATTRIBUTES = %w[category_id merchant_id updated_at].freeze

  # Key in transactions.extra marking a pending the sync excluded on its own, as
  # stale or as the duplicate of a booking.
  AUTO_EXCLUDED_PENDING_KEY = "auto_excluded_stale_pending".freeze

  # Raised when a split would be replaced or removed while one of its parts is
  # a leg of a confirmed transfer. Destroying that part destroys the transfer
  # and leaves the other leg behind as a standalone entry, so the transfer has
  # to be unlinked first.
  class SplitPartTransferredError < StandardError; end
  # A split part is one side of a confirmed refund link. A subclass, so every
  # caller that refuses a transferred part refuses this too.
  class SplitPartRefundLinkedError < SplitPartTransferredError; end

  attr_accessor :unsplitting

  monetize :amount

  # A blank form value casts to nil, which the NOT NULL column refuses.
  normalizes :excluded, with: ->(excluded) { excluded || false }, apply_to_nil: true

  belongs_to :account
  belongs_to :transfer, optional: true
  belongs_to :import, optional: true
  belongs_to :parent_entry, class_name: "Entry", optional: true
  belongs_to :reconciled_by_statement, class_name: "AccountStatement", optional: true

  # Mirrors chk_entries_reconciled_at_present_when_statement_set so a direct
  # assignment surfaces a validation error rather than a StatementInvalid.
  validates :reconciled_at, presence: true, if: -> { reconciled_by_statement_id.present? }

  has_many :child_entries, class_name: "Entry", foreign_key: :parent_entry_id, dependent: :destroy
  # Read side only, so a transaction can say which bills it paid. The foreign key
  # already nullifies on delete, so this adds no lifecycle behaviour.
  has_many :recurring_allocations, dependent: nil, inverse_of: :entry

  delegated_type :entryable, types: Entryable::TYPES, dependent: :destroy, inverse_of: :entry
  accepts_nested_attributes_for :entryable

  # Manual, Bluecoins-style reconciliation status. Distinct from Transaction#pending?
  # (which reflects the bank/provider's own pending-vs-posted status) and from the
  # sync-time duplicate-claim logic in Account::ProviderImportAdapter (which already
  # auto-matches/merges manual entries against later bank-synced transactions).
  #
  # This is a user-controlled flag for manually checking entries off against a
  # paper/PDF statement — line-by-line, the way a checkbook register works. The
  # column exists on every entry, but the UI only surfaces it for manual
  # (unsynced) accounts, i.e. `account.manual?` — synced accounts already have
  # duplicate-matching (Account::ProviderImportAdapter) and statement-level
  # reconciliation (AccountStatement, Account::ReconciliationManager).
  # Declare the type explicitly so the enum remains bootable while a long-lived
  # web process refreshes its schema metadata after the column migration.
  attribute :reconciled_status, :string, default: "unreconciled"
  enum :reconciled_status, {
    unreconciled: "unreconciled", # default — not yet checked against a statement
    cleared: "cleared",           # confirmed to appear on a statement, not yet locked in
    reconciled: "reconciled"      # statement period fully reconciled; treat as locked
  }, default: "unreconciled", validate: true

  # Order the manual reconciliation status advances through when a user
  # clicks the reconcile badge, e.g. on the transaction row or detail view.
  # Derived from the enum (not hardcoded) so it can't drift from it if a
  # status is ever renamed or added.
  RECONCILED_STATUS_CYCLE = reconciled_statuses.keys.freeze

  validates :date, :name, :amount, :currency, presence: true
  validates :date, uniqueness: { scope: [ :account_id, :entryable_type ] }, if: -> { valuation? }
  validates :date, comparison: { greater_than: -> { min_supported_date } }
  validates :external_id, uniqueness: { scope: [ :account_id, :source ] }, if: -> { external_id.present? && source.present? }

  validate :cannot_unexclude_split_parent
  validate :split_child_date_matches_parent
  # Only user edits are held to a refund link's rules. A bank sync saves
  # without this context, so it can never make a linked entry unsavable.
  validate :refund_link_rules_still_hold, on: :user_edit

  # new_record? && import_id.blank? keeps this to genuinely new manual
  # entries -- excludes CSV imports (which have their own, separately
  # decided blank-name handling) and any unrelated re-validation of an
  # already-persisted entry (background jobs, resaves) that happens to see
  # a blank name for some other reason. external_id/source are also excluded
  # (via !statement_cleared?) because Account::ProviderImportAdapter sets both at
  # find_or_initialize_by time, before this callback runs -- without that
  # guard, a first-time sync of a provider transaction with no name (e.g.
  # Plaid omitting both merchant_name and original_description) would get a
  # synthetic "Category - Merchant" name instead of surfacing the blank-name
  # presence error the same way a manual blank submission would.
  before_validation :set_default_name, if: -> {
    new_record? && import_id.blank? && name.blank? && !statement_cleared? &&
      entryable_type == "Transaction" && account&.family&.auto_generate_transaction_names?
  }

  before_destroy :prevent_individual_child_deletion, if: :split_child?
  after_save :track_earliest_saved_date, if: :saved_change_to_date?
  # A sign flip can break a refund link. The transaction row is locked before
  # the entry's own update, in the order every refund path takes (transaction,
  # then entry), so the cleanup after the save waits for no one.
  before_save -> { Refund.lock_legs(entryable_id) }, if: :amount_sign_changing?
  after_save -> { entryable.release_refund_links_after_sign_change!(*saved_change_to_amount) }, if: -> { transaction? && saved_change_to_amount? }

  # Any other write of `excluded` (a user toggling it, a rule) ends the
  # "excluded automatically" state, so a later booking cannot override it. This
  # also covers a write of the same value, e.g. a user excluding the entry from a
  # page loaded before the sync excluded it.
  before_save :clear_auto_excluded_pending_mark, if: -> { @excluded_assigned }
  after_save -> { @excluded_assigned = false }

  # Split rows in the order they were entered. Without an ORDER BY PostgreSQL
  # returns them in physical order, which shifts as rows are rewritten.
  scope :in_split_order, -> { order(:created_at, :id) }

  scope :visible, -> {
    joins(:account).where(accounts: { status: [ "draft", "active" ] })
  }

  scope :chronological, -> {
    order(
      date: :asc,
      Arel.sql("CASE WHEN entries.entryable_type = 'Valuation' THEN 1 ELSE 0 END") => :asc,
      created_at: :asc,
      id: :asc
    )
  }

  scope :reverse_chronological, -> {
    order(
      date: :desc,
      Arel.sql("CASE WHEN entries.entryable_type = 'Valuation' THEN 1 ELSE 0 END") => :desc,
      created_at: :desc,
      id: :desc
    )
  }

  # Manual reconciliation scopes (see reconciled_status enum above)
  scope :needs_reconciliation, -> { where(reconciled_status: [ :unreconciled, :cleared ]) }
  scope :cleared_or_reconciled, -> { where(reconciled_status: [ :cleared, :reconciled ]) }

  # Statement-import reconciliation scopes - see AddReconciliationToEntries.
  # Named distinctly from the reconciled_status enum's auto-generated
  # `reconciled` / `unreconciled` scopes above (different concept: this is
  # import-time dedup against AccountStatement, not the manual clear/reconcile
  # toggle on manual accounts).
  scope :statement_reconciled, -> { where.not(reconciled_at: nil) }
  scope :statement_unreconciled, -> { where(reconciled_at: nil) }
  scope :reconciled_by_statement, ->(statement) { where(reconciled_by_statement_id: statement) }

  # Pending transaction scopes - check Transaction.extra for provider pending flags
  # Works with any provider that stores pending status in extra["provider_name"]["pending"]
  scope :pending, -> {
    joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
      .where(Transaction.pending_sql)
  }

  scope :excluding_pending, -> {
    # For non-Transaction entries (Trade, Valuation), always include
    # For Transaction entries, exclude if any provider marks it pending
    where(<<~SQL.squish)
      entries.entryable_type != 'Transaction'
      OR NOT EXISTS (
        SELECT 1 FROM transactions t
        WHERE t.id = entries.entryable_id
        AND (#{Transaction::PENDING_CHECK_SQL})
      )
    SQL
  }

  SPLIT_PARENT_SQL = "EXISTS (SELECT 1 FROM entries ce WHERE ce.parent_entry_id = entries.id)".freeze
  private_constant :SPLIT_PARENT_SQL

  scope :excluding_split_parents, -> { where("NOT #{SPLIT_PARENT_SQL}") }

  # Non-excluded entries plus split parents. split! excludes the parent so its
  # children are not counted twice, but the parent is still the charge the bank
  # made, so anything matching real payments (bills) keeps it. Every other
  # excluded entry is dropped: user exclusions and system ones alike (stale
  # pending entries, pending duplicates of a posted transaction).
  scope :not_excluded_or_split_parent, -> { where("entries.excluded = FALSE OR #{SPLIT_PARENT_SQL}") }

  # Balance updates: reconciliation valuations. On linked accounts most of them
  # are the provider's daily balance, kept as a waypoint by
  # Account::CurrentBalanceManager#preserve_anchor_as_reconciliation_if_stale.
  # Opening and current anchors are not included.
  scope :balance_updates, -> {
    where(entryable_type: "Valuation", entryable_id: Valuation.reconciliation.select(:id))
  }

  scope :excluding_balance_updates, -> {
    where(<<~SQL.squish)
      entries.entryable_type != 'Valuation'
      OR NOT EXISTS (
        SELECT 1 FROM valuations v
        WHERE v.id = entries.entryable_id AND v.kind = 'reconciliation'
      )
    SQL
  }

  # The entries in `ids` and the children of any of them that was split, which
  # stand in for their excluded parent wherever money is counted.
  scope :with_split_children, ->(ids) { where(id: ids).or(where(parent_entry_id: ids)) }

  # Future-dated entries haven't happened yet, so "actual" reporting (budgets,
  # income statement, insights) should not count them until their date
  # arrives -- see Entry#scheduled?.
  scope :excluding_scheduled, -> { where("entries.date <= ?", Date.current) }

  # Find stale pending transactions (pending for more than X days with no matching posted version)
  scope :stale_pending, ->(days: 8) {
    pending.where("entries.date < ?", days.days.ago.to_date)
  }

  # Ids among `entry_ids` that have split children, as a Set, in one query that
  # loads no child rows. Shared by the web and API list views to avoid N+1.
  def self.split_parent_ids_among(entry_ids)
    return Set.new if entry_ids.blank?

    where(parent_entry_id: entry_ids).distinct.pluck(:parent_entry_id).to_set
  end

  # Family-scoped query for Enrichable#clear_ai_cache
  def self.family_scope(family)
    joins(:account).where(accounts: { family_id: family.id })
  end

  # Uncategorized transaction entries on draft or active accounts.
  # Caller is responsible for scoping to accessible entries before applying this scope.
  #
  # Uses Transaction::UNCATEGORIZED_EXCLUDED_KINDS rather than TRANSFER_KINDS so
  # the badge count and Quick Categorize wizard cover exactly what the
  # Transactions "Uncategorized" filter lists — notably the budget-tracked
  # loan_payment / investment_contribution transfers the dashboard already
  # counts, which were previously uncategorizable from any surface (#2592).
  scope :uncategorized_transactions, -> {
    joins(:account)
      .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
      .where(accounts: { status: %w[draft active] })
      .where(transactions: { category_id: nil })
      .where.not(transactions: { kind: Transaction::UNCATEGORIZED_EXCLUDED_KINDS })
      .where(Refund::NOT_CONFIRMED_REFUND_SQL)
      .where(entries: { excluded: false })
  }

  # Returns uncategorized entries whose name matches the given filter string.
  # Used by the Quick Categorize Wizard to preview which transactions a rule would affect.
  # @param entries [ActiveRecord::Relation] pre-scoped entries (caller controls authorization)
  def self.uncategorized_matching(entries, filter, transaction_type = nil)
    sanitized = sanitize_sql_like(filter.gsub(/\s+/, " ").strip)
    scope = entries
              .uncategorized_transactions
              .where("BTRIM(REGEXP_REPLACE(entries.name, '[[:space:]]+', ' ', 'g')) ILIKE ?", "%#{sanitized}%")

    scope = case transaction_type
    when "income"  then scope.where("entries.amount < 0")
    when "expense" then scope.where("entries.amount >= 0")
    else scope
    end

    scope.includes(entryable: :merchant).order(entries: { date: :desc }).to_a
  end

  # Auto-exclude stale pending transactions for an account
  # Called during sync to clean up pending transactions that never posted
  # @param account [Account] The account to clean up
  # @param days [Integer] Number of days after which pending is considered stale (default: 8)
  # @param mark [Boolean] Remember on the transaction that the exclusion was automatic,
  #   so an import that later books the same bank id can re-activate the entry
  #   (see Account::ProviderImportAdapter). Entries excluded by the user carry no mark.
  # @return [Integer] Number of entries excluded
  def self.auto_exclude_stale_pending(account:, days: 8, mark: false)
    stale_entries = account.entries.stale_pending(days: days).where(excluded: false)
    count = stale_entries.count

    if count > 0
      if mark
        transaction do
          # Re-check under a row lock: an entry the user excluded, or the import
          # claimed, since the query above keeps its state and gets no mark.
          # Transactions first, then entries: the same order as a Transaction
          # save, which touches its entry, so the two cannot deadlock.
          transaction_ids = Transaction.where(id: stale_entries.select(:entryable_id)).order(:id).lock.pluck(:id)
          ids = stale_entries.where(entryable_id: transaction_ids).order(:id).lock("FOR UPDATE OF entries").pluck(:id)

          Transaction.where(id: Entry.where(id: ids).select(:entryable_id))
            .update_all([ "extra = COALESCE(extra, '{}'::jsonb) || jsonb_build_object(?::text, true)", AUTO_EXCLUDED_PENDING_KEY ])
          count = Entry.where(id: ids).update_all(excluded: true, updated_at: Time.current)
        end
      else
        stale_entries.update_all(excluded: true, updated_at: Time.current)
      end
      Rails.logger.info("Auto-excluded #{count} stale pending transaction(s) for account #{account.id} (#{account.name})") if count > 0
    end

    count
  end

  def excluded=(value)
    @excluded_assigned = true
    super
  end

  # True for a pending entry that auto_exclude_stale_pending(mark: true) or
  # reconcile_pending_duplicates excluded.
  def auto_excluded_pending?
    excluded? && entryable.is_a?(Transaction) && entryable.extra&.dig(AUTO_EXCLUDED_PENDING_KEY) == true
  end

  # Excludes a pending that looks like the duplicate of a booking, and marks the
  # exclusion as automatic: amount and date can also match a different purchase,
  # which then books under its own id and must be re-activated by the import.
  # Returns false, changing nothing, when the entry was excluded or booked since
  # it was loaded.
  def exclude_reconciled_pending!
    with_split_lock do |txn|
      next false if excluded? || !txn&.pending?

      # Mark last: writing `excluded` clears the mark.
      update!(excluded: true)
      txn.update!(extra: txn.extra.merge(AUTO_EXCLUDED_PENDING_KEY => true))
    end
  end

  # Makes an automatically excluded pending a normal entry again. Re-checks the
  # mark under the row locks: a user who excluded the entry since it was loaded
  # has cleared it, and their exclusion must stand.
  def reactivate_auto_excluded_pending!
    with_split_lock do
      update!(excluded: false) if auto_excluded_pending? # also drops the mark
    end
  end

  # Retroactively reconcile pending transactions that have a matching posted version
  # This handles duplicates created before reconciliation code was deployed
  #
  # @param account [Account, nil] Specific account to clean up, or nil for all accounts
  # @param dry_run [Boolean] If true, only report what would be done without making changes
  # @param date_window [Integer] Days to search forward for posted matches (default: 8)
  # @param amount_tolerance [Float] Percentage difference allowed for fuzzy matching (default: 0.25)
  # @return [Hash] Stats about what was reconciled
  def self.reconcile_pending_duplicates(account: nil, dry_run: false, date_window: 8, amount_tolerance: 0.25)
    stats = { checked: 0, reconciled: 0, details: [] }

    not_pending_sql = Transaction.not_pending_sql

    # Get pending entries to check
    scope = Entry.pending.where(excluded: false)
    scope = scope.where(account: account) if account

    scope.includes(:account, :entryable).find_each do |pending_entry|
      stats[:checked] += 1
      acct = pending_entry.account

      # PRIORITY 1: Look for posted transaction with EXACT amount match
      # CRITICAL: Only search forward in time - posted date must be >= pending date
      exact_candidates = acct.entries
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
        .where.not(id: pending_entry.id)
        .where(currency: pending_entry.currency)
        .where(amount: pending_entry.amount)
        .where(source: pending_entry.source) # one provider's pending is never another provider's duplicate
        .where(date: pending_entry.date..(pending_entry.date + date_window.days)) # Posted must be ON or AFTER pending date
        .where(not_pending_sql)
        .limit(2) # Only need to know if 0, 1, or 2+ candidates
        .to_a # Load limited records to avoid COUNT(*) on .size

      # Handle exact match - auto-exclude only if exactly ONE candidate (high confidence)
      # Multiple candidates = ambiguous = skip to avoid excluding wrong entry
      # The posted match must also be unambiguous the other way round: two
      # same-amount pendings would otherwise both be excluded against one booking,
      # hiding the one that has not booked yet (#2013).
      if exact_candidates.size == 1
        # Also no fuzzy suggestion then: it would point every pending at the same booking.
        next unless sole_pending_for?(exact_candidates.first, date_window: date_window)

        posted_match = exact_candidates.first
        detail = {
          pending_id: pending_entry.id,
          pending_name: pending_entry.name,
          pending_amount: pending_entry.amount.to_f,
          pending_date: pending_entry.date,
          posted_id: posted_match.id,
          posted_name: posted_match.name,
          posted_amount: posted_match.amount.to_f,
          posted_date: posted_match.date,
          account: acct.name,
          match_type: "exact"
        }
        next unless dry_run || pending_entry.exclude_reconciled_pending!

        stats[:details] << detail
        stats[:reconciled] += 1

        unless dry_run
          Rails.logger.info("Reconciled pending→posted duplicate: excluded entry #{pending_entry.id} (#{pending_entry.name}) matched to #{posted_match.id}")
        end
        next
      end
      # Two exact bookings: a name match would just pick one of them at random.
      next if exact_candidates.size > 1

      # PRIORITY 2: If no exact match, try fuzzy amount match for tip adjustments
      # Store as SUGGESTION instead of auto-excluding (medium confidence)
      pending_amount = pending_entry.amount.abs
      min_amount = pending_amount
      max_amount = pending_amount * (1 + amount_tolerance)

      fuzzy_date_window = 3
      candidates = acct.entries
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
        .where.not(id: pending_entry.id)
        .where(currency: pending_entry.currency)
        .where(source: pending_entry.source)
        .where(date: pending_entry.date..(pending_entry.date + fuzzy_date_window.days)) # Posted ON or AFTER pending
        .where("ABS(entries.amount) BETWEEN ? AND ?", min_amount, max_amount)
        .where(not_pending_sql)

      # Match by name similarity (first 3 words)
      name_words = pending_entry.name.downcase.gsub(/[^a-z0-9\s]/, "").split.first(3).join(" ")
      if name_words.present?
        matching_candidates = candidates.select do |c|
          c_words = c.name.downcase.gsub(/[^a-z0-9\s]/, "").split.first(3).join(" ")
          name_words == c_words
        end

        # Only suggest if there's exactly ONE matching candidate
        # Multiple matches = ambiguous (e.g., recurring gas station visits) = skip
        if matching_candidates.size == 1
          fuzzy_match = matching_candidates.first

          detail = {
            pending_id: pending_entry.id,
            pending_name: pending_entry.name,
            pending_amount: pending_entry.amount.to_f,
            pending_date: pending_entry.date,
            posted_id: fuzzy_match.id,
            posted_name: fuzzy_match.name,
            posted_amount: fuzzy_match.amount.to_f,
            posted_date: fuzzy_match.date,
            account: acct.name,
            match_type: "fuzzy_suggestion"
          }
          stats[:details] << detail

          unless dry_run
            # Store suggestion on the pending entry instead of auto-excluding
            pending_transaction = pending_entry.entryable
            if pending_transaction.is_a?(Transaction)
              existing_extra = pending_transaction.extra || {}
              unless existing_extra["potential_posted_match"].present?
                pending_transaction.update!(
                  extra: existing_extra.merge(
                    "potential_posted_match" => {
                      "entry_id"      => fuzzy_match.id,
                      "reason"        => "fuzzy_amount_match",
                      "posted_amount" => fuzzy_match.amount.to_s,
                      "confidence"    => "medium",
                      "dismissed"     => false,
                      "detected_at"   => Date.current.to_s
                    }
                  )
                )
                Rails.logger.info("Stored duplicate suggestion for entry #{pending_entry.id} (#{pending_entry.name}) → #{fuzzy_match.id}")
              end
            end
          end
        elsif matching_candidates.size > 1
          Rails.logger.info("Skipping fuzzy reconciliation for #{pending_entry.id} (#{pending_entry.name}): #{matching_candidates.size} ambiguous candidates")
        end
      end
    end

    stats
  end

  # True when no other live pending could claim this posted entry: the same
  # amount/currency lookup Account::ProviderImportAdapter#find_pending_transaction
  # runs at import time, seen from the posted side.
  def self.sole_pending_for?(posted_entry, date_window:)
    posted_entry.account.entries.pending
      .where(excluded: false)
      .where(currency: posted_entry.currency)
      .where(amount: posted_entry.amount)
      .where(source: posted_entry.source)
      .where(date: (posted_entry.date - date_window.days)..posted_entry.date)
      .limit(2)
      .count == 1
  end
  private_class_method :sole_pending_for?

  def classification
    amount.negative? ? "income" : "expense"
  end

  def lock_saved_attributes!
    super
    entryable.lock_saved_attributes!
  end

  # Columns no rule condition or action reads: how an entry was edited, and
  # import and reconciliation bookkeeping. Any other column counts, so a
  # column rules start reading later can't be missed.
  RULE_INPUT_IGNORED_COLUMNS = %w[
    updated_at locked_attributes user_modified
    import_locked reconciled_at reconciled_by_statement_id
  ].freeze

  # What rules can read from this transaction. Taken before an edit and passed
  # to apply_immediate_rules_later, so an edit that changed nothing (same
  # values, or only fields the person may not change) runs no rules. Tags are
  # read from the database, since toggle_tag! bypasses the loaded association,
  # unless the caller already has them.
  def rule_input_snapshot(tag_ids: nil)
    return unless transaction?

    [
      attributes.except(*RULE_INPUT_IGNORED_COLUMNS),
      entryable.attributes.except(*RULE_INPUT_IGNORED_COLUMNS),
      (tag_ids || Tagging.where(taggable: entryable).pluck(:tag_id)).map(&:to_s).sort
    ]
  end

  # Rules set to "apply immediately" run for this transaction after a person
  # created or changed it. With changed_from (a rule_input_snapshot from before
  # the edit) they only run when the edit changed something.
  def apply_immediate_rules_later(changed_from: nil)
    return unless transaction?
    return if changed_from && changed_from == rule_input_snapshot

    Rule.apply_immediately_later(account.family, entryable_id)
  end

  # Enqueues an account sync whose window starts at the earliest date this
  # entry has occupied since it was loaded, so balances are recomputed from
  # wherever the entry used to sit.
  #
  # Later saves (lock_saved_attributes!, mark_user_modified!) reset
  # date_previously_was, so the earliest date tracked across saves is used too.
  # Starting the window after the old date would seed the incremental balance
  # calculation from a balance that still includes this entry.
  #
  # @return [void]
  def sync_account_later
    sync_start_date = [ @earliest_saved_date, date_previously_was, date ].compact.min unless destroyed?
    @earliest_saved_date = nil
    self.class.sync_account_from(account, sync_start_date)

    # No scheduled? gate here: schedule_for judges "future" in the family's
    # time zone, and the app-zone check would skip entries that are still
    # tomorrow for the family.
    EntryScheduledSyncJob.schedule_for(self) unless destroyed?
  end

  # Whether the last save changed anything a sync depends on. Call it right
  # after the save, before any follow-up write resets saved_changes.
  def saved_changes_affect_balances?
    return true if (saved_changes.keys - DESCRIPTIVE_ATTRIBUTES).any?

    descriptive = entryable.is_a?(Transaction) ? DESCRIPTIVE_TRANSACTION_ATTRIBUTES : %w[updated_at]
    (entryable.saved_changes.keys - descriptive).any?
  end

  def entryable_name_short
    entryable_type.demodulize.underscore
  end

  # True when this entry's name isn't distinguishing on its own -- either it's
  # the auto-generated fallback label, or it just repeats the entryable's own
  # category name. Used to keep name-based grouping/matching (Quick Categorize,
  # recurring smart-fill evidence) from treating unrelated transactions that
  # happen to share a generic name as if they were the same thing.
  def generic_name?
    return false if name.blank?

    normalized = name.strip
    # Checked across every supported locale, not just the current one -- a
    # name generated (or saved by a background job) under one locale must
    # still read as generic when this is later checked under another.
    return true if LanguagesHelper::SUPPORTED_LOCALES.any? { |locale| normalized.casecmp?(I18n.t("transactions.unknown_name", locale: locale)) }
    return false unless entryable_type == "Transaction"

    category = entryable&.category
    category.present? && category.any_locale_display_name_matches?(normalized)
  end

  def balance_trend(entries, balances)
    Balance::TrendCalculator.new(self, entries, balances).trend
  end

  def linked?
    external_id.present?
  end

  # A manually entered entry dated after today (e.g. an upcoming bill or
  # expected paycheck). Scheduled entries are excluded from balance
  # calculations until their date arrives -- see Balance::SyncCache and
  # Balance::ForwardCalculator#calc_end_date.
  def scheduled?
    date > Date.current
  end

  # Reconciliation state, following the Quicken uncleared / cleared / reconciled
  # model. Only the last state is stored -- see AddReconciliationToEntries.
  #
  # @return [Symbol] :uncleared, :cleared or :reconciled
  def reconciliation_state
    return :reconciled if statement_reconciled?
    return :cleared if statement_cleared?

    :uncleared
  end

  # The institution has acknowledged this transaction: it either arrived from a
  # provider, or was entered by hand and later claimed by one (which stamps
  # external_id and source -- see Account::ProviderImportAdapter). Derived rather
  # than stored so it cannot drift, and deliberately not user-settable: this is a
  # fact about where the entry came from, not an opinion about it.
  #
  # Named distinctly from the reconciled_status enum's auto-generated `cleared?`
  # (manual clear/reconcile toggle on manual accounts -- a different concept).
  def statement_cleared?
    external_id.present? || source.present?
  end

  # A statement has been matched against this transaction. Unlike
  # statement_cleared?, this is a judgement -- made by a statement import, or by
  # the user directly -- so it is stored and can be undone.
  #
  # Named distinctly from the reconciled_status enum's auto-generated
  # `reconciled?` (manual clear/reconcile toggle on manual accounts).
  def statement_reconciled?
    reconciled_at.present?
  end

  # @param statement [AccountStatement, nil] the statement providing the evidence
  def mark_reconciled!(statement: nil, at: Time.current)
    update!(reconciled_at: at, reconciled_by_statement: statement)
  end

  def unmark_reconciled!
    update!(reconciled_at: nil, reconciled_by_statement: nil)
  end

  # Checks if entry should be protected from provider sync overwrites.
  # This does NOT prevent user from editing - only protects from automated sync.
  #
  # @return [Boolean] true if entry should be skipped during provider sync
  def protected_from_sync?
    excluded? || user_modified? || import_locked?
  end

  # Bulk-marks the entries of the given transactions as user-modified so a
  # later provider sync won't overwrite them (issue #1977). Used by merchant
  # merge/convert/unlink flows, which reassign merchant_id directly on
  # transactions and must protect that manual change from being reverted.
  #
  # Accepts a Transaction relation (preferred — the selection runs as a
  # subquery so large merges/unlinks don't materialize ids or hit SQL
  # parameter limits) or an explicit array of ids.
  #
  # @param transactions [ActiveRecord::Relation, Array<String>] Transactions or their ids
  # @return [void]
  def self.mark_user_modified_for_transactions!(transactions)
    entryable_ids =
      if transactions.is_a?(ActiveRecord::Relation)
        transactions.select(:id)
      else
        ids = Array(transactions).compact.uniq
        return if ids.empty?
        ids
      end

    where(entryable_type: "Transaction", entryable_id: entryable_ids).update_all(user_modified: true)
  end

  # Marks entry as user-modified after manual edit.
  # Called when user edits any field to prevent provider sync from overwriting.
  #
  # @return [Boolean] true if successfully marked
  def mark_user_modified!
    return true if user_modified?
    update!(user_modified: true)
  end

  # Returns the reason this entry is protected from sync, or nil if not protected.
  # Priority: excluded > user_modified > import_locked
  #
  # @return [Symbol, nil] :excluded, :user_modified, :import_locked, or nil
  def protection_reason
    return :excluded if excluded?
    return :user_modified if user_modified?
    return :import_locked if import_locked?
    nil
  end

  # Returns array of field names that are locked on entry and entryable.
  #
  # @return [Array<String>] locked field names
  def locked_field_names
    entry_keys = locked_attributes&.keys || []
    entryable_keys = entryable&.locked_attributes&.keys || []
    (entry_keys + entryable_keys).uniq
  end

  # Returns hash of locked field names to their lock timestamps.
  # Combines locked_attributes from both entry and entryable.
  # Parses ISO8601 timestamps stored in locked_attributes.
  #
  # @return [Hash{String => Time}] field name to lock timestamp
  def locked_fields_with_timestamps
    combined = (locked_attributes || {}).merge(entryable&.locked_attributes || {})
    combined.transform_values do |timestamp|
      Time.zone.parse(timestamp.to_s) rescue timestamp
    end
  end

  # Clears protection flags so provider sync can update this entry again.
  # Clears user_modified, import_locked flags, and all locked_attributes
  # on both the entry and its entryable.
  #
  # @return [void]
  # The transaction row is locked before the entry is written: auto-matching's
  # displacement locks transactions, then entries, and the same order here
  # keeps the two from deadlocking on one leg.
  def unlock_for_sync!
    self.class.transaction do
      entryable&.lock!
      update!(user_modified: false, import_locked: false, locked_attributes: {})
      entryable&.update!(locked_attributes: {})
    end
  end

  def split_parent?
    child_entries.exists?
  end

  # Splits this entry unless it stopped being splittable. Two callers (the split dialog, two
  # split rules, a rule and an API request) can both pass a splittable? check before either
  # inserts children, and split! only validates its own amounts, so without the lock both sets
  # of children would land and the amount would count twice. A provider sync can also mark the
  # transaction pending or a transfer in between, and a refund link can land just before the
  # lock (Refund.lock_legs takes the same row), so those are re-checked too. Returns true
  # when it split.
  def split_once!(splits, lock_attributes: false)
    with_split_lock do |txn|
      next false if split_parent? || excluded? || txn&.transfer? || txn&.pending? || txn&.refund_linked?

      txn&.drop_refund_suggestions!
      split!(splits, lock_attributes: lock_attributes)
      true
    end
  end

  # Replaces the children of a split under the same lock, so a concurrent unsplit can't be undone
  # and two edits can't both insert children. Returns false when the entry is no longer a split
  # parent. Editing an existing split doesn't re-check whether the parent is pending or a transfer:
  # it creates no new split. Raises SplitPartTransferredError while a part is a leg of a confirmed transfer
  # or a confirmed refund link.
  def resplit!(splits)
    with_split_lock do
      next false unless split_parent?

      unsplit!
      split!(splits)
      true
    end
  end

  # Unsplits under the same lock. Returns false when another caller already did. Raises
  # SplitPartTransferredError while a part is a leg of a confirmed transfer or a confirmed refund link,
  # and RecordInvalid when refunds kept from the parts come to more than the purchase.
  def unsplit_once!(keep_refunds: false)
    self.class.transaction do
      lock_split_refund_legs! if keep_refunds
      with_split_lock do
        next false unless split_parent?

        unsplit!(keep_refunds: keep_refunds)
        refuse_refunds_above_amount! if keep_refunds
        true
      end
    end
  end

  # Deletes this entry for a user. A split is refused like unsplit! while a part
  # is a leg of a confirmed transfer or a confirmed refund link: deleting the
  # parent takes the part and its link with it, without the user asking.
  # Syncs and imports that remove entries call destroy! directly.
  def destroy_unless_split_part_transferred!
    return destroy! unless split_parent?

    with_split_lock do
      refuse_while_split_part_transferred! if split_parent?
      destroy!
    end
  end

  def split_child?
    parent_entry_id.present?
  end

  # The other side of a split: a child's parent, or a parent's children. Both
  # sides are the same money. Siblings are not: each child is its own part.
  def split_counterparts
    self.class.where(id: parent_entry_id).or(self.class.where(parent_entry_id: id))
  end

  # Splits this entry into child entries. Marks parent as excluded.
  #
  # @param splits [Array<Hash>] array of { name:, amount:, notes:, category_id:, merchant_id:, tag_ids:, excluded: } hashes.
  #   merchant_id and tag_ids are optional per split and fall back to the parent's merchant / no tags.
  # @param lock_attributes [Boolean] locks the category and merchant each split sets on its child, so
  #   rules further down (or a later run) don't overwrite them. Tags are only ever added by rules.
  # @return [Array<Entry>] the created child entries
  def split!(splits, lock_attributes: false)
    total = splits.sum { |s| s[:amount].to_d }
    unless total == amount
      raise ActiveRecord::RecordInvalid.new(self), "Split amounts must sum to parent amount (expected #{amount}, got #{total})"
    end

    self.class.transaction do
      children = splits.map do |split_attrs|
        child_transaction = Transaction.new(
          category_id: split_attrs[:category_id],
          merchant_id: split_attrs[:merchant_id].presence || entryable.try(:merchant_id),
          tag_ids: split_attrs[:tag_ids] || [],
          kind: entryable.try(:kind),
          investment_activity_label: entryable.try(:investment_activity_label)
        )
        if lock_attributes
          locked_at = Time.current
          child_transaction.locked_attributes = split_attrs.slice(:category_id, :merchant_id).compact_blank.keys.index_with { locked_at }
        end

        child_entries.create!(
          account: account,
          date: date,
          name: split_attrs[:name],
          amount: split_attrs[:amount],
          currency: currency,
          notes: split_attrs[:notes],
          import: import,
          import_locked: import_locked,
          excluded: TRUTHY_VALUES.include?(split_attrs[:excluded]),
          entryable: child_transaction
        )
      end

      update!(excluded: true)
      mark_user_modified!

      children
    end
  end

  # Advances reconciled_status to the next state in RECONCILED_STATUS_CYCLE,
  # wrapping back to :unreconciled after :reconciled. Used by the quick-toggle
  # UI control so a single click/tap moves a transaction through the same
  # None -> Cleared -> Reconciled flow Bluecoins uses.
  def advance_reconciled_status!
    current_index = RECONCILED_STATUS_CYCLE.index(reconciled_status) || 0
    next_status = RECONCILED_STATUS_CYCLE[(current_index + 1) % RECONCILED_STATUS_CYCLE.length]
    update!(reconciled_status: next_status)
  end

  # True when a part of this split is a leg of a confirmed transfer.
  def split_part_transferred?
    part_ids = split_part_transaction_ids

    Transfer.confirmed.where(outflow_transaction_id: part_ids)
      .or(Transfer.confirmed.where(inflow_transaction_id: part_ids))
      .exists?
  end

  # Removes split children and restores parent entry. With `keep_refunds`, the
  # refunds of a purchase's parts move back to the parent first, instead of
  # refusing, when the user can write to all their accounts. A part that is
  # itself a linked refund still refuses, since the parent can carry only one
  # link as a refund.
  def unsplit!(keep_refunds: false)
    self.class.transaction do
      refuse_while_split_part_transferred!(allow_refunded_parts: keep_refunds)
      move_part_refunds_to_parent! if keep_refunds

      child_entries.each do |child|
        child.unsplitting = true
        child.destroy!
      end
      update!(excluded: false)
    end
  end

  class << self
    # `family` is positional (not a keyword) on purpose: several callers pass
    # the filters as a bare keyword-style hash (`search(status: [...])`), and
    # a keyword parameter here would capture those as kwargs instead.
    def search(params, family = nil)
      EntrySearch.new(params, family: family).build_query(all)
    end

    # arbitrary cutoff date to avoid expensive sync operations
    def min_supported_date
      30.years.ago.to_date
    end

    # Lock the selected entries before a bulk update. Lock the transactions
    # first, then the entries. Order each set by id.
    #
    # Transfer::Matcher locks in the same order, so a concurrent match cannot
    # deadlock with a bulk update. Callers that update several permission
    # groups must lock the full selection here first: per-group locks use
    # different orders across concurrent requests.
    #
    # The ids must already be authorized by the caller.
    def lock_for_bulk_update!(entry_ids)
      ids = Array.wrap(entry_ids).compact.uniq
      return [] if ids.empty?

      transaction_ids = unscoped.where(id: ids, entryable_type: "Transaction").distinct.pluck(:entryable_id)
      Transaction.where(id: transaction_ids).order(:id).lock.pluck(:id)
      unscoped.where(id: ids).reorder(:id).lock("FOR UPDATE OF entries").to_a
    end

    # A purchase must not be dated after its refunds, and every save checks
    # that against the other leg's current date. When one date is given to
    # both legs, saving them in this order never passes through an invalid
    # state: incoming entries moving later first, then outgoing ones, then
    # incoming entries moving earlier.
    def bulk_save_order(entries, date)
      # Cast as the date attribute does: an invalid date is nil here and
      # left for validation to reject.
      date = ActiveModel::Type::Date.new.cast(date)
      return entries unless date

      entries.each_with_index.sort_by do |entry, index|
        rank = if entry.amount.negative?
          date >= entry.date ? 0 : 2
        else
          1
        end
        [ rank, index ]
      end.map(&:first)
    end

    # Sets the manual reconciliation status for every transaction on the
    # account. Split parents stay out: the activity list hides them and shows
    # their children instead.
    #
    # Lock the entries in ascending id order before the update. Bulk updates
    # and Transfer::Matcher take entry locks in that order too, so a
    # concurrent request cannot deadlock with this account-wide write.
    #
    # Reconciling is not an edit, so this leaves user_modified and the saved
    # attributes alone. It does bump updated_at because the cached transaction
    # row key includes it.
    def set_reconciled_status_for_account!(account, status)
      status = status.to_s
      raise ArgumentError, "Unknown reconciled status: #{status}" unless reconciled_statuses.key?(status)

      scope = where(account: account, entryable_type: "Transaction").excluding_split_parents

      transaction do
        scope.reorder(:id).lock("FOR UPDATE OF entries").pluck(:id)
        scope.update_all(reconciled_status: status, updated_at: Time.current)
      end
    end

    # Bulk update entries with the given parameters.
    #
    # No authorization happens here: callers must scope the relation to entries
    # the user may change (e.g. Current.annotatable_entries, Account.writable_by)
    # and pass only the fields that permission allows
    # (AccountShare::ANNOTATE_* for annotate-only shares), and must resolve
    # category, merchant and tag IDs through the family.
    #
    # Tags are handled separately from other entryable attributes because they use
    # a join table (taggings) rather than a direct column. This means:
    # - category_id: nil means "no category" (column value)
    # - tag_ids: [] means "delete all taggings" (join table operation)
    #
    # To avoid accidentally clearing tags when only updating other fields,
    # tags are only modified when explicitly requested via update_tags: true.
    #
    # With a block, yields each transaction entry whose values actually changed
    # (see Entry#rule_input_snapshot), e.g. to run immediate rules on them.
    #
    # @param bulk_update_params [Hash] The parameters to update
    # @param update_tags [Boolean] Whether to update tags (default: false)
    def bulk_update!(bulk_update_params, update_tags: false)
      bulk_attributes = {
        date: bulk_update_params[:date],
        notes: bulk_update_params[:notes],
        name: bulk_update_params[:name],
        reconciled_status: bulk_update_params[:reconciled_status],
        entryable_attributes: {
          category_id: bulk_update_params[:category_id],
          merchant_id: bulk_update_params[:merchant_id]
        }.compact_blank
      }.compact_blank

      tag_ids = Array.wrap(bulk_update_params[:tag_ids]).reject(&:blank?)
      has_updates = bulk_attributes.present? || update_tags

      return 0 unless has_updates

      updated_count = 0

      # account_id => earliest of old/new date, for entries whose date moved
      sync_windows = {}
      rescheduled_ids = []

      transaction do
        # Lock before reading membership. A concurrent match cannot then turn a
        # selected entry into a matched leg between the read and the update.
        selected_entry_ids = all.except(:includes).pluck(:id)
        locked_entries = lock_for_bulk_update!(selected_entry_ids)
        ActiveRecord::Associations::Preloader.new(
          records: locked_entries,
          associations: [ :account, :entryable ]
        ).call

        # Resolve the matched-transfer set inside the transaction, after the
        # locks, so it reflects a match that committed before the lock.
        transfer_leg_entry_ids =
          if bulk_attributes[:date].present? || bulk_attributes[:entryable_attributes].present?
            Entry.unscoped.where(id: locked_entries.map(&:id), entryable_type: "Transaction")
              .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
              .where(<<~SQL.squish)
                EXISTS (
                  SELECT 1 FROM transfers
                  WHERE transfers.inflow_transaction_id = transactions.id
                     OR transfers.outflow_transaction_id = transactions.id
                )
              SQL
              .pluck("entries.id")
              .to_set
          else
            Set.new
          end

        # Tags before the edit for all entries in one query, not one per entry.
        tag_ids_before = if block_given?
          Tagging.where(taggable_type: "Transaction", taggable_id: locked_entries.map(&:entryable_id))
                 .pluck(:taggable_id, :tag_id)
                 .group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
        end

        bulk_save_order(locked_entries, bulk_attributes[:date]).each do |entry|
          changed = false
          if block_given?
            tags_before = tag_ids_before.fetch(entry.entryable_id, [])
            before = entry.rule_input_snapshot(tag_ids: tags_before)
          end
          # Whether this row's changes should lock saved attributes / mark
          # user-modified. Reconciling is a verification action, not an
          # edit — the single-row Entry#advance_reconciled_status! (used by
          # the quick-toggle badge) never locks anything, so a bulk
          # reconcile-only update shouldn't either. If reconciled_status is
          # combined with a real edit (category, notes, etc.) in the same
          # bulk update, the usual locking still applies to those fields.
          lockable_change = false

          # Update standard attributes
          if bulk_attributes.present?
            attrs = bulk_attributes.dup
            attrs.delete(:date) if entry.split_child?
            attrs.delete(:entryable_attributes) unless entry.transaction?
            # reconciled_status is a manual-accounts-only concept — synced accounts
            # already have duplicate-matching + statement-level reconciliation.
            # It is also a transaction concept: valuations and trades have no
            # badge and the reconciliation indicator never counts them.
            attrs.delete(:reconciled_status) unless entry.transaction? && entry.account.manual?

            # A matched transfer leg keeps its date, and only the outflow of a
            # categorizable transfer owns a category. Never apply a merchant
            # to a transfer. This also preserves the categorize wizard, which
            # intentionally includes loan_payment and investment_contribution
            # outflows.
            if transfer_leg_entry_ids.include?(entry.id)
              attrs.delete(:date)

              if attrs[:entryable_attributes].present?
                category_id = attrs[:entryable_attributes][:category_id]

                if category_id.present? && entry.transaction.category_editable?
                  attrs[:entryable_attributes] = { category_id: category_id }
                else
                  attrs.delete(:entryable_attributes)
                end
              end
            end

            # A linked refund's category is its purchase's.
            if attrs[:entryable_attributes]&.key?(:category_id) && entry.transaction? && entry.transaction.category_set_on_refunded_purchase?
              attrs[:entryable_attributes] = attrs[:entryable_attributes].except(:category_id)
              attrs.delete(:entryable_attributes) if attrs[:entryable_attributes].empty?
            end

            if attrs.present?
              attrs[:entryable_attributes] = attrs[:entryable_attributes].dup if attrs[:entryable_attributes].present?
              attrs[:entryable_attributes][:id] = entry.entryable_id if attrs[:entryable_attributes].present?
              entry.assign_attributes(attrs)
              entry.save!(context: %i[update user_edit])
              entry.transaction.record_category_usage! if entry.transaction?
              changed = true
              lockable_change = attrs.except(:reconciled_status).present?

              if entry.saved_change_to_date?
                window_start = entry.saved_change_to_date.compact.min
                sync_windows[entry.account] = [ sync_windows[entry.account], window_start ].compact.min
                rescheduled_ids << entry.id
              end
            end
          end

          # Handle tags separately - only when explicitly requested
          if update_tags && entry.transaction?
            entry.transaction.tag_ids = tag_ids
            entry.transaction.save!
            entry.entryable.lock_attr!(:tag_ids) if entry.transaction.tags.any?
            changed = true
            lockable_change = true
          end

          if changed
            if lockable_change
              entry.lock_saved_attributes!
              entry.mark_user_modified!
            end
            if block_given?
              tags_after = update_tags && entry.transaction? ? entry.transaction.tag_ids : tags_before
              yield entry if before != entry.rule_input_snapshot(tag_ids: tags_after)
            end
            updated_count += 1
          end
        end
      end

      # Moving a date changes balances (and may make an entry scheduled), so
      # mirror Entry#sync_account_later -- once per account, not per entry.
      sync_windows.each { |account, window_start| sync_account_from(account, window_start) }
      EntryScheduledSyncJob.schedule_for_entries(Entry.unscoped.where(id: rescheduled_ids)) if rescheduled_ids.any?

      updated_count
    end

    # Queues a sync of `account` from `window_start_date`. A running sync has
    # already read its window, and sync_later would reuse it without widening
    # it (Sync#expand_window_if_needed only widens a pending one), so it is
    # asked for a full resync once it finishes, as Sync#queue_full_resync
    # does -- checked under its lock, so a sync that finished meanwhile is not
    # flagged after it read the flag. That lock is taken once every open
    # transaction has committed: held inside one, with a bulk update's entry
    # rows or a finalizing sync's own row, it would be taken in no fixed order
    # against other syncs' locks. Run after a commit, the caller's changes
    # have committed, so a failure to queue is reported rather than raised
    # into it; run straight away, with no transaction open, it raises as before.
    def sync_account_from(account, window_start_date)
      deferred = false
      ActiveRecord.after_all_transactions_commit do
        running = account.syncs.visible.where(status: "syncing").first
        flagged = running&.with_lock do
          running.syncing? && running.update!(full_resync_requested: true)
        end

        account.sync_later(window_start_date: window_start_date) unless flagged
      rescue => e
        raise unless deferred

        Rails.logger.error("Error queueing a sync for Account (#{account.id}): #{e.message}")
        Sentry.capture_exception(e)
      end
      deferred = true
    end
  end

  private
    # Works on the stored row: the loaded transaction may predate the sync
    # that wrote the mark.
    def clear_auto_excluded_pending_mark
      return unless entryable_type == "Transaction" && entryable_id

      Transaction.where(id: entryable_id).where("transactions.extra ->> ? IS NOT NULL", AUTO_EXCLUDED_PENDING_KEY)
        .update_all([ "extra = extra - ?::text", AUTO_EXCLUDED_PENDING_KEY ])

      if association(:entryable).loaded? && entryable.extra&.key?(AUTO_EXCLUDED_PENDING_KEY)
        entryable.extra = entryable.extra.except(AUTO_EXCLUDED_PENDING_KEY)
      end
    end

    # Takes FOR UPDATE on the transaction row, then on this entry (lock! also reloads both), always
    # in that order so the split methods can't deadlock each other. Yields the transaction, or nil
    # for other entryables.
    #
    # Explicit transaction + lock!, not with_lock: Entry#transaction is the delegated_type
    # accessor for the Transaction entryable, so with_lock silently never yields.
    def with_split_lock
      self.class.transaction do
        txn = entryable if entryable.is_a?(Transaction)
        txn&.lock!
        lock!
        yield txn
      end
    end

    # Replacing or removing the parts deletes them, and a confirmed refund link
    # on one would go with it unasked, so the user unlinks it first. A pending
    # suggestion just disappears with its part. Refund.lock_legs takes the
    # parts' rows locked here, so a link made at the same time waits too.
    # Locks the parts' transfers and then the parts, the order Transfer#confirm!
    # and Transfer#destroy! take them in, so a transfer created, confirmed or
    # removed on a part at the same time waits and the check sees it.
    def refuse_while_split_part_transferred!(allow_refunded_parts: false)
      part_ids = split_part_transaction_ids.pluck(:entryable_id)
      lock_transfers_on(part_ids)
      Transaction.where(id: part_ids).order(:id).lock.pluck(:id)
      raise SplitPartTransferredError, "Remove the transfer on a split part before changing the split" if split_part_transferred?
      raise SplitPartRefundLinkedError, "Unlink the refund on a split part before changing the split" if split_part_refund_linked?(include_purchases: !(allow_refunded_parts && split_refunds_writable?))
    end

    def lock_transfers_on(transaction_ids)
      Transfer.where(outflow_transaction_id: transaction_ids).or(Transfer.where(inflow_transaction_id: transaction_ids)).order(:id).lock.pluck(:id)
    end

    def split_part_refund_linked?(include_purchases: true)
      part_ids = split_part_transaction_ids
      links = Refund.confirmed.where(inflow_transaction_id: part_ids)
      links = links.or(Refund.confirmed.where(outflow_transaction_id: part_ids)) if include_purchases
      links.exists?
    end

    # Moves the parts' confirmed refund links to the parent, without the link
    # checks: the parent is still excluded and a split parent at this point. The
    # refunds take the parent's category, as a link does. A pending suggestion
    # goes with its part, as in every other split change.
    def move_part_refunds_to_parent!
      moved = Refund.confirmed.where(outflow_transaction_id: split_part_transaction_ids)
      ids = moved.pluck(:id)
      return if ids.empty?

      Refund.where(id: ids).update_all(outflow_transaction_id: entryable_id, updated_at: Time.current)
      Refund.where(id: ids).includes(:inflow_transaction).find_each(&:copy_purchase_category)
      Entry.where(entryable_type: "Transaction", entryable_id: Refund.where(id: ids).select(:inflow_transaction_id)).touch_all
    end

    # The parent fits every refund its parts did, unless one part is negative:
    # a 200 purchase split into 250 and -50 can carry a 230 refund, and income
    # split into 100 and -200 can't carry any. Only
    # refunds in the purchase's currency count, as exchange rates may take the
    # others above it (Refund#refund_fits_purchase).
    def refuse_refunds_above_amount!
      refund_ids = Refund.confirmed.where(outflow_transaction_id: entryable_id).pluck(:inflow_transaction_id)
      return if refund_ids.empty?

      refunded = Entry.where(entryable_type: "Transaction", entryable_id: refund_ids, currency: currency).sum(:amount).abs
      return if amount.positive? && refunded <= amount

      errors.add(:base, :refunds_above_purchase)
      raise ActiveRecord::RecordInvalid, self
    end

    def split_part_transaction_ids
      child_entries.where(entryable_type: "Transaction").select(:entryable_id)
    end

    # Remembers the earliest date this entry had before any save that changed
    # it, for sync_account_later to use as the sync window start.
    #
    # @return [Date]
    def track_earliest_saved_date
      @earliest_saved_date = [ @earliest_saved_date, date_before_last_save ].compact.min
    end

    def cannot_unexclude_split_parent
      return unless excluded_changed?(from: true, to: false) && split_parent?

      errors.add(:excluded, "cannot be toggled off for a split transaction")
    end

    # A user edit may not move a refund before its purchase, push the refunds
    # past the purchase amount, or move a purchase after its refunds. Only the
    # attribute that changed is checked, so an unrelated edit to an entry whose
    # link drifted through a sync still saves. The amount cap holds only where
    # the refunds share the purchase's currency: across currencies the rate
    # alone can tip a full refund over, so that is allowed
    # (Transaction#over_refunded?). A blank amount or date is left to the
    # presence validations.
    def refund_link_rules_still_hold
      return unless transaction? && amount.present? && date.present?
      return unless amount_changed? || date_changed? || currency_changed?
      return if amount.zero?

      # Locks this transaction (and a refund's purchase) the way Refund.lock_legs
      # does, so a link made at the same time waits and the links read below
      # are current, and the link's checks then see this edit.
      purchase_id = Refund.where(inflow_transaction_id: entryable_id).pick(:outflow_transaction_id) if amount.negative?
      Refund.lock_legs(*[ entryable_id, purchase_id ].compact)
      # A split purchase's refunds are on its parts, which take its date.
      part_ids = date_changed? && amount.positive? ? split_part_transaction_ids.pluck(:entryable_id) : []
      Refund.lock_legs(*part_ids) if part_ids.any?

      if amount.negative? && (link = Refund.confirmed.find_by(inflow_transaction_id: entryable_id))
        # A link made between the read and the lock above: lock its purchase
        # too. This is the one lock out of id order; should it ever meet a
        # lock cycle, Postgres aborts one side and nothing is half-saved.
        Refund.lock_legs(link.outflow_transaction_id) unless link.outflow_transaction_id == purchase_id
        refund_edit_fits_purchase(link)
      elsif amount.positive?
        purchase_edit_keeps_refunds(Refund.confirmed.where(outflow_transaction_id: [ entryable_id, *part_ids ]).includes(inflow_transaction: :entry).to_a)
      end
    end

    def amount_sign_changing?
      transaction? && persisted? && will_save_change_to_amount? && amount_in_database && amount &&
        (amount_in_database <=> 0) != (amount <=> 0)
    end

    def refund_edit_fits_purchase(link)
      purchase = link.purchase_entry
      return unless purchase

      errors.add(:date, :before_refunded_purchase) if date_changed? && date < purchase.date
      return unless (amount_changed? || currency_changed?) && currency == purchase.currency

      purchase_transaction = link.outflow_transaction
      remaining = purchase_transaction.refundable_remaining(excluding: link)
      return unless remaining && amount_money.abs > remaining

      if Refund.accounts_visible?([ purchase.account_id ]) && purchase_transaction.refunds_visible?(excluding: link)
        errors.add(:amount, :exceeds_refunded_purchase, remaining: remaining.format)
      else
        errors.add(:amount, :exceeds_refunded_purchase_hidden)
      end
    end

    def purchase_edit_keeps_refunds(links)
      return if links.empty?

      # The messages quote the refunds' date and total only to a user who can
      # see every one of them.
      visible = Refund.accounts_visible?(links.filter_map { |link| link.refund_entry&.account_id })

      if date_changed? && (earliest = links.filter_map { |link| link.refund_entry&.date }.min) && date > earliest
        visible ? errors.add(:date, :after_its_refunds, date: I18n.l(earliest)) : errors.add(:date, :after_its_refunds_hidden)
      end
      return unless amount_changed? || currency_changed?
      return unless links.all? { |link| link.refund_entry&.currency == currency }

      refunded = entryable.refunded_amount(currency: currency)
      return unless refunded && amount_money < refunded

      visible ? errors.add(:amount, :below_refunded, refunded: refunded.format) : errors.add(:amount, :below_refunded_hidden)
    end

    def split_child_date_matches_parent
      return unless split_child? && date_changed?
      return unless parent_entry.present?
      return if date == parent_entry.date

      errors.add(:date, "must match the parent transaction date for split children")
    end

    def prevent_individual_child_deletion
      return if destroyed_by_association || unsplitting

      throw :abort
    end

    # Deliberately does not fall back to a generic label like "Unknown
    # transaction" when neither is set -- leaving the name blank with no
    # category or merchant selected either still fails the presence
    # validation below, so a transaction can never end up with no
    # information distinguishing it from any other.
    def set_default_name
      # Category#display_name, not #name -- default categories store the
      # translated label in the `name` column itself (see Category#display_name),
      # so using the raw column here would save whatever locale the category
      # happened to be created under instead of the one the user just picked
      # it in.
      # entryable can be unset if entryable_type was assigned without the
      # nested entryable_attributes that would normally build it (e.g. a
      # malformed API request) -- guard the dereference instead of raising.
      parts = [ entryable&.category&.display_name.presence, entryable&.merchant&.name.presence ].compact
      self.name = parts.join(" - ") if parts.any?
    end
end
