# Folds one security row into another that stands for the same instrument and
# deletes it, moving everything that references it: holdings, trades, lots,
# prices, splits, tags, classification proposals, constituents, family
# benchmarks, watchlist items and import mappings, and a classification a
# person asserted. Rows the target already has for the same key win, except
# holdings, where the most recently written row for an (account, date,
# currency) is kept, and splits, where a manual row outranks a provider's
# (Security::Split.move!). Accounts that referenced the merged row are synced
# afterwards so their holdings and balances are rebuilt on one row.
class Security::Merger
  # Who asserted a classification, by how far it outranks the rest: a person by
  # hand, then a person approving a proposal. Unlisted sources rank zero.
  PERSON_RANKS = { "ai" => 1, "manual" => 2 }.freeze

  COUNTS = %i[holdings_moved holdings_removed trades lots references].freeze

  # What the last merge! moved, and the accounts it touched.
  attr_reader :counts, :account_ids

  # Merges each of `sources` into `into` in one transaction, so a group
  # merges whole or not at all, and adds the accounts it touched to
  # `account_ids` once it commits. Returns the summed counts. A task merging
  # several groups calls sync_accounts after its last merge: a sync queued
  # between merges can be absorbed by one already running.
  def self.merge_group!(sources, into:, account_ids:)
    counts = COUNTS.index_with(0)
    touched = Set.new

    Security.transaction do
      sources.each do |source|
        merger = new(from: source, into: into)
        merger.merge!(sync: false)
        merger.counts.each { |key, value| counts[key] += value }
        touched.merge(merger.account_ids)
      end
    end

    account_ids.merge(touched)
    counts
  end

  # Queues one sync per account. A failed dispatch is recorded in the debug
  # log and the rest still go out: the merges are committed, so a rerun
  # cannot rediscover the account.
  def self.sync_accounts(account_ids)
    Account.where(id: account_ids.to_a).find_each do |account|
      account.sync_later
    rescue StandardError => e
      Rails.logger.error("Security merge: sync dispatch failed for account #{account.id}: #{e.message}")
      DebugLogEntry.capture(
        category: "sync",
        level: "error",
        message: "Sync dispatch failed after a security merge",
        source: name,
        account: account,
        metadata: { error_class: e.class.name, error_message: e.message }
      )
    end
  end

  def initialize(from:, into:)
    @from = from
    @into = into
    @counts = COUNTS.index_with(0)
    @account_ids = []
  end

  # `condition` is checked against the locked source row, for callers whose
  # reason to merge could have changed since they last read it. `sync: false`
  # leaves syncing the affected accounts (account_ids) to the caller.
  def merge!(condition: nil, sync: true)
    return into if from.id == into.id

    @account_ids = Security.transaction do
      locked = Security.where(id: [ from.id, into.id ]).order(:id).lock.to_a
      source = locked.find { |security| security.id == from.id }
      target = locked.find { |security| security.id == into.id }
      # A concurrent merge already removed the row.
      next [] unless locked.size == 2
      next [] if condition && !condition.call(source)

      referencing_account_ids.tap do
        now = Time.current
        move_holdings!
        @counts[:trades] = Trade.where(security_id: from.id).update_all(security_id: into.id, updated_at: now)
        move_lots!(now)
        move_unless_target_has(Security::Price, :date, :currency)
        Security::Split.move!(from: from, to: into)
        move_classification_proposals!
        move_benchmarks!
        move_unless_target_has(WatchlistItem, :family_id)
        move_taggings!
        move_import_mappings!(now)
        kept = classification_from(source, target).merge(move_constituents!(source, target, now))
        source.reload.destroy!
        # After the source is gone, and without validating: another row of
        # the same ticker can still exist while a group is merged.
        into.update_attribute(:name, from.name) if into.name.blank? && from.name.present?
        # Last, and without validations or callbacks: a target invalid for an
        # unrelated reason must not roll the merge back, and the name save
        # above must not rewrite a region copied here.
        target.update_columns(kept.merge(updated_at: now)) if kept.any?
      end
    end

    Account.where(id: @account_ids).find_each(&:sync_later) if sync
    into
  end

  private
    attr_reader :from, :into

    def referencing_account_ids
      trade_entries = Entry.where(entryable_type: "Trade", entryable_id: Trade.where(security_id: from.id).select(:id))
      lots = HoldingLot.where(security_id: from.id).or(HoldingLot.where(origin_security_id: from.id))
      holdings = Holding.where(security_id: from.id).or(Holding.where(provider_security_id: from.id))

      [ holdings, trade_entries, lots ].flat_map { |scope| scope.distinct.pluck(:account_id) }.uniq
    end

    # Holdings keep the time they were written: it decides which row wins a
    # collision with a later source in the group, and the current provider
    # holdings are read by their latest write date.
    def move_holdings!
      collisions = Holding.where(security_id: from.id)
        .joins(Holding.sanitize_sql_array([ <<~SQL, into.id ]))
          INNER JOIN holdings kept ON kept.security_id = ?
            AND kept.account_id = holdings.account_id
            AND kept.date = holdings.date
            AND kept.currency = holdings.currency
        SQL
        .pluck("holdings.id", "holdings.updated_at", "kept.id", "kept.updated_at")

      stale_ids = collisions.map { |id, updated_at, kept_id, kept_updated_at| updated_at > kept_updated_at ? kept_id : id }
      @counts[:holdings_removed] = Holding.where(id: stale_ids).delete_all

      @counts[:holdings_moved] = Holding.where(security_id: from.id).update_all(security_id: into.id)
      @counts[:references] += Holding.where(provider_security_id: from.id).update_all(provider_security_id: into.id)
      # A holding remapped away from a provider security that is now the
      # security it points to is no longer remapped.
      Holding.where(security_id: into.id, provider_security_id: into.id)
        .update_all(provider_security_id: nil, security_locked: false)
    end

    def move_lots!(now)
      lots = HoldingLot.where(security_id: from.id)
      @counts[:lots] = lots.count
      HoldingLot.move!(derived: lots.derived, opening: lots.opening, to: into)
      @counts[:references] += HoldingLot.where(origin_security_id: from.id).update_all(origin_security_id: into.id, updated_at: now)
    end

    def move_unless_target_has(model, *key_columns)
      table = model.arel_table
      kept = table.alias("kept")
      same_key = key_columns.map { |column| kept[column].eq(table[column]) }.reduce(:and)
      kept_row = Arel::SelectManager.new.from(kept).project(Arel.sql("1")).where(kept[:security_id].eq(into.id).and(same_key))

      rows = model.where(security_id: from.id)
      rows.where(kept_row.exists).delete_all
      rows.update_all(security_id: into.id, updated_at: Time.current)
    end

    def move_classification_proposals!
      source = from.classification_proposals
      target = into.classification_proposals
      # A reviewed decision survives a collision with a pending suggestion.
      # Within the same review state, keep the destination's proposal.
      target.pending.where(family_id: source.where.not(status: "pending").select(:family_id)).delete_all
      source.where(family_id: target.select(:family_id)).delete_all
      # Approval compares this time with the provider's classification time.
      source.update_all(security_id: into.id)
    end

    # A classification a person asserted survives the merge when it outranks
    # the target's and the target is not locked, both read under the merge
    # lock. An answer without an asset class claims nothing, so the provider
    # classifies the target instead. A blank sub-class keeps the target's as
    # Security::ClassificationProposal#proposed_attributes does on approval,
    # and a fund with no region of its own loses the one its listing implies.
    # update_columns skips the callbacks that would otherwise apply that rule.
    def classification_from(source, target)
      return {} if source.asset_class.blank? || target.classification_locked?
      return {} unless PERSON_RANKS.fetch(source.classification_source, 0) > PERSON_RANKS.fetch(target.classification_source, 0)

      keep_sub_class = source.asset_sub_class.blank? &&
        (source.asset_class == target.asset_class ||
          (target.asset_class.blank? && target.asset_sub_class.in?(%w[etf mutual_fund])))
      attributes = { sector: source.sector, industry: source.industry, region: source.region }.compact_blank.merge(
        asset_class: source.asset_class,
        classification_source: source.classification_source,
        classification_locked: source.classification_locked
      )
      attributes[:asset_sub_class] = source.asset_sub_class.presence unless keep_sub_class

      sub_class = attributes.key?(:asset_sub_class) ? attributes[:asset_sub_class] : target.asset_sub_class
      if source.region.blank? && sub_class.in?(%w[etf mutual_fund]) &&
          target.region.present? && target.region == Security::REGIONS.dig(target.country_code.to_s.upcase, "region")
        attributes[:region] = nil
      end
      attributes
    end

    # A target the provider has already answered, with rows or an empty list,
    # keeps its answer; the source's rows go with the source. Otherwise the
    # target takes a source's rows and their fetch stamps, and the replacement
    # time moves so an import already reading the target keeps them
    # (Security#store_constituents). An empty answer is not carried over: the
    # target would read as answered and refuse a later source's rows.
    def move_constituents!(source, target, now)
      return {} if target.constituents_fetched_at.present? || Security::Constituent.exists?(security_id: target.id)
      return {} unless Security::Constituent.where(security_id: source.id).update_all(security_id: target.id, updated_at: now).positive?

      { constituents_fetched_at: source.constituents_fetched_at, constituents_fetched_from: source.constituents_fetched_from, constituents_replaced_at: now }
    end

    # An import that chose the source security keeps its choice, so reopening
    # it shows the surviving security rather than a deleted one.
    def move_import_mappings!(now)
      Import::Mapping.where(mappable_type: "Security", mappable_id: from.id)
        .update_all(mappable_id: into.id, updated_at: now)
    end

    # A family that benchmarks both keeps the target's row, made primary when
    # the source's row was. The source's row goes first, so the family never
    # holds two primaries.
    def move_benchmarks!
      promoted = FamilyBenchmark.where(security_id: from.id, primary: true)
        .where(family_id: FamilyBenchmark.where(security_id: into.id).select(:family_id))
        .pluck(:family_id)
      move_unless_target_has(FamilyBenchmark, :family_id)
      FamilyBenchmark.where(security_id: into.id, family_id: promoted).update_all(primary: true, updated_at: Time.current)
    end

    def move_taggings!
      taggings = Tagging.where(taggable_type: "Security", taggable_id: from.id)
      taggings.where(tag_id: Tagging.where(taggable_type: "Security", taggable_id: into.id).select(:tag_id)).delete_all
      taggings.update_all(taggable_id: into.id, updated_at: Time.current)
    end
end
