class Transfer::Creator
  # Raised when the submitted idempotency key already belongs to an entry,
  # but that entry's transfer doesn't match the current request (different
  # destination/amount/date/tags) — i.e. a stale key from a cached form, or a
  # key reused for a different API request, rather than a genuine
  # double-submit. See #find_existing_transfer.
  StaleIdempotencyKeyError = Class.new(StandardError)

  # date may be nil: a new transfer is then made today, and a retry of a keyed
  # request matches the transfer made on whichever day the first one was.
  def initialize(family:, source_account_id:, destination_account_id:, date:, amount:, exchange_rate: nil, source_fee_amount: nil, destination_fee_amount: nil, tag_ids: nil, idempotency_key: nil)
    @family = family
    @source_account = family.accounts.find(source_account_id) # early throw if not found
    @destination_account = family.accounts.find(destination_account_id) # early throw if not found
    @requested_date = date
    @date = date || Date.current
    @amount = amount.to_d
    @source_fee_amount = source_fee_amount.to_d
    @destination_fee_amount = destination_fee_amount.to_d
    @tag_ids = Array(tag_ids).reject(&:blank?)
    @idempotency_key = idempotency_key

    if exchange_rate.present?
      rate_value = exchange_rate.to_d
      raise ArgumentError, "exchange_rate must be greater than 0" unless rate_value > 0
      @exchange_rate = rate_value
    else
      @exchange_rate = nil
    end
  end

  def create
    raise ArgumentError, "source_fee_amount must be non-negative" if source_fee_amount.negative?
    raise ArgumentError, "destination_fee_amount must be non-negative" if destination_fee_amount.negative?

    # Sequential double-submit guard: the form was already submitted
    # successfully once (double-click, browser retry, user reopening the
    # dialog after a slow response) and the first request already committed
    # by the time this one runs. Return the existing transfer instead of
    # creating a second, identical one.
    # A key already taken by a different request is refused here, before the
    # inflow is built: converting its amount can fail on a missing rate and
    # would hide the conflict behind that error.
    if idempotency_key && (keyed_entry = keyed_source_entry)
      existing_transfer = matching_transfer(keyed_entry)
      raise StaleIdempotencyKeyError unless existing_transfer

      return replayed(existing_transfer)
    end

    fees_category if source_fee_amount > 0 || destination_fee_amount > 0

    transfer = Transfer.new(
      inflow_transaction: inflow_transaction,
      outflow_transaction: outflow_transaction,
      status: "confirmed",
      amount: amount
    )

    # requires_new: true opens a savepoint rather than joining whatever
    # transaction the caller may already be in, so a RecordNotUnique below
    # only rolls back this block, not any outer transaction - keeping the
    # retry lookup in the rescue usable instead of hitting
    # PG::InFailedSqlTransaction (see Account::ReconciliationManager for the
    # same fix applied to valuations, and the CodeRabbit/Codex findings that
    # prompted it).
    Transfer.transaction(requires_new: true) do
      if source_fee_amount > 0
        transfer.fee_transactions << build_source_fee_transaction
      end
      if destination_fee_amount > 0
        transfer.fee_transactions << build_destination_fee_transaction
      end
      transfer.save!
      apply_tags!(transfer) if tag_ids.any?
    end

    # After commit, including a caller's own transaction, so a reconcile
    # error can never roll back the transfer. Only the inflow can resolve a
    # transfer pledge. Queued before the sync is scheduled, so an error
    # scheduling the sync cannot skip it once the transfer is saved.
    GoalPledge::Reconciler.run_after_commit(transfer.inflow_transaction.entry)

    transfer.sync_account_later

    transfer
  rescue ActiveRecord::RecordNotUnique
    # Concurrent-request backstop: two near-simultaneous submissions both
    # passed the pre-check above (neither saw the other's row yet) and both
    # reached #create. The partial unique index on entries(account_id,
    # idempotency_key) lets exactly one leg's INSERT win, which rolls back
    # this entire Transfer.transaction block (no half-created transfer left
    # behind). Return the winning transfer instead of creating a duplicate
    # or raising a raw DB error to the user.
    #
    # The INSERT hitting the unique index proves an entry with this key
    # already exists on source_account, but find_existing_transfer only
    # returns it when it matches the current request - so a nil here means
    # the key belongs to a *different*, stale request (e.g. a cached form
    # resubmitted with a new destination/amount/date), not a genuine retry.
    # Surface that distinctly instead of re-raising the raw DB error.
    existing_transfer = idempotency_key && find_existing_transfer
    raise StaleIdempotencyKeyError unless existing_transfer

    replayed(existing_transfer)
  end

  private
    attr_reader :family, :source_account, :destination_account, :date, :requested_date, :amount, :exchange_rate, :source_fee_amount, :destination_fee_amount, :tag_ids, :idempotency_key

    # Scoped to source_account + idempotency_key so it only ever finds a
    # transfer this same key could plausibly refer to, but the key alone
    # isn't enough: a stale hidden field (Turbo Drive cache, reopened
    # dialog) can resubmit an old key for a request that's since changed
    # destination/amount/date. Verifying those fields against the request
    # keeps a genuinely different transfer from being silently discarded
    # in favor of returning the old one.
    def find_existing_transfer
      keyed_entry = keyed_source_entry
      matching_transfer(keyed_entry) if keyed_entry
    end

    def keyed_source_entry
      source_account.entries.find_by(idempotency_key: idempotency_key)
    end

    def matching_transfer(keyed_entry)
      transfer = keyed_entry.entryable.try(:transfer)
      transfer if transfer && matches_request?(transfer)
    end

    # Compares against every persisted effect of #create, not just accounts
    # and date/amount - a retry with the same key but a different
    # exchange_rate or fee would otherwise be reported as "success" while
    # silently keeping the old inflow amount and fee entries.
    #
    # inflow_converted_amount re-applies the request's exchange_rate to
    # compare against what's actually persisted, rather than trying to
    # recover the original request's exchange_rate from stored state (it
    # isn't persisted anywhere - only its effect on the inflow amount is).
    # Between two currencies, a request that names no rate asked for whatever
    # rate the lookup gave at the time, which is not stored either, and the
    # rates can change before a retry (a later import adds the exact day), so
    # the inflow is not compared then. That also lets such a retry replay a
    # transfer made with an explicit rate: omitted means "as it was", the same
    # as an omitted date. Accounts, date, outflow amount, fees and tags still
    # have to match.
    def matches_request?(transfer)
      outflow_entry = transfer.outflow_transaction.entry
      inflow_entry = transfer.inflow_transaction.entry
      matching_date = requested_date || outflow_entry.date

      outflow_entry.account_id == source_account.id &&
        inflow_entry.account_id == destination_account.id &&
        outflow_entry.date == matching_date &&
        outflow_entry.amount == amount &&
        # The stored amount is rounded to numeric(19, 4); the converted amount is not.
        (rate_looked_up? || inflow_entry.amount == inflow_converted_amount(matching_date).round(4) * -1) &&
        transfer.derived_source_fee_amount == source_fee_amount &&
        transfer.derived_destination_fee_amount == destination_fee_amount &&
        # Rules and the user can add tags after the transfer is made, so a
        # retry only needs the tags it asked for to still be there.
        (requested_tag_ids - transfer.outflow_transaction.tag_ids).empty?
    end

    # The first request may have saved the transfer and then failed to schedule
    # the sync (a queue outage), so a retry schedules it again. Jobs are
    # enqueued after commit, so that failure can leave a pending Sync row with
    # no job behind it, and sync_later joins a waiting sync without enqueuing
    # one. A job is queued again for each sync of the two accounts that has
    # never been attempted and was already waiting; one that has a job skips
    # the duplicate (Sync#perform only starts a pending sync).
    def replayed(transfer)
      waiting = [ transfer.from_account, transfer.to_account ].compact.uniq.flat_map do |account|
        account.syncs.where(status: "pending", last_attempted_at: nil, cancel_requested_at: nil).to_a
      end
      transfer.sync_account_later
      waiting.each { |sync| SyncJob.perform_later(sync) }
      transfer
    end

    def rate_looked_up?
      exchange_rate.nil? && source_account.currency != destination_account.currency
    end

    # Every leg gets a role-specific suffix except the outflow (find_existing_transfer
    # looks it up by the bare key). This matters because the unique index is
    # scoped per account_id, and the form doesn't prevent selecting the same
    # account as both source and destination - without distinct suffixes,
    # the inflow (and a fee leg sharing its primary leg's account) would
    # collide with another leg under that same account instead of with a
    # genuine duplicate submission. A key belongs to its source account, so
    # the legs written on the destination also carry the source's id: two
    # sources paying the same destination under one key are separate transfers. Deliberately its own column, not
    # external_id/source - see
    # db/migrate/20260902180400_add_idempotency_key_to_entries.rb for why
    # reusing those provider-linkage fields here would be wrong.
    def entry_idempotency_attrs(leg: :outflow)
      return {} unless idempotency_key

      key = case leg
      when :outflow then idempotency_key
      when :inflow, :destination_fee then "#{idempotency_key}-#{leg}-#{source_account.id}"
      else "#{idempotency_key}-#{leg}"
      end
      { idempotency_key: key }
    end

    def requested_tag_ids
      @requested_tag_ids ||= tag_ids.empty? ? [] : family.tags.where(id: tag_ids).pluck(:id)
    end

    def apply_tags!(transfer)
      resolved_ids = requested_tag_ids
      return if resolved_ids.empty?

      [ transfer.outflow_transaction, transfer.inflow_transaction ].each do |transaction|
        transaction.tag_ids = resolved_ids
      end
    end

    def outflow_transaction
      name = "#{name_prefix} to #{destination_account.name}"
      kind = outflow_transaction_kind

      Transaction.new(
        kind: kind,
        category: (investment_contributions_category if kind == "investment_contribution"),
        entry: source_account.entries.build(
          amount: amount,
          currency: source_account.currency,
          date: date,
          name: name,
          user_modified: true,
          **entry_idempotency_attrs(leg: :outflow)
        )
      )
    end

    def investment_contributions_category
      source_account.family.investment_contributions_category
    end

    def inflow_transaction
      name = "#{name_prefix} from #{source_account.name}"

      net_inflow = inflow_converted_amount(date)

      Transaction.new(
        kind: "funds_movement",
        entry: destination_account.entries.build(
          amount: net_inflow * -1,
          currency: destination_account.currency,
          date: date,
          name: name,
          user_modified: true,
          **entry_idempotency_attrs(leg: :inflow)
        )
      )
    end

    def build_source_fee_transaction
      fee_category = fees_category
      Transaction.new(
        kind: "standard",
        category: fee_category,
        entry: source_account.entries.build(
          amount: source_fee_amount,
          currency: source_account.currency,
          date: date,
          name: "Transfer fee — #{name_prefix} to #{destination_account.name}",
          **entry_idempotency_attrs(leg: :source_fee)
        )
      )
    end

    def build_destination_fee_transaction
      fee_category = fees_category
      Transaction.new(
        kind: "standard",
        category: fee_category,
        entry: destination_account.entries.build(
          amount: destination_fee_amount,
          currency: destination_account.currency,
          date: date,
          name: "Transfer fee — #{name_prefix} from #{source_account.name}",
          **entry_idempotency_attrs(leg: :destination_fee)
        )
      )
    end

    # Looked up before the transfer is saved, in its own savepoint: two first
    # fee transfers can race to create the category, and the loser reads the
    # winner's row instead of failing the transfer.
    def fees_category
      @fees_category ||= begin
        name = I18n.t("models.category.defaults.fees")
        begin
          Category.transaction(requires_new: true) { family.categories.find_or_create_by!(name: name) }
        rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
          family.categories.find_by!(name: name)
        end
      end
    end

    def inflow_converted_amount(on)
      Money.new(amount.abs, source_account.currency)
           .exchange_to(
             destination_account.currency,
             date: on,
             custom_rate: exchange_rate
           ).amount
    end

    def outflow_transaction_kind
      Transfer.kind_for_account(destination_account, from_account: source_account)
    end

    def name_prefix
      if destination_account.liability?
        "Payment"
      else
        "Transfer"
      end
    end
end
