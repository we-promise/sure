class Transfer::Creator
  # Raised when the submitted idempotency key already belongs to an entry,
  # but that entry's transfer doesn't match the current request (different
  # destination/amount/date) — i.e. a stale key from a cached form rather
  # than a genuine double-submit. See #find_existing_transfer.
  #
  # request_differs? is true only when the kept signature of the creating
  # request proves this one is different. Without it (expired or evicted),
  # a replay of the creating request after an edit looks the same, so the
  # caller must keep the key, which blocks a second transfer.
  # A zero or negative rate, or a negative fee. An ArgumentError, as callers
  # caught before, but its own class, so a caller can map it to a message
  # without hiding unrelated argument errors.
  class InvalidAmountsError < ArgumentError; end

  class StaleIdempotencyKeyError < StandardError
    def initialize(request_differs: false)
      @request_differs = request_differs
      super("stale idempotency key")
    end

    def request_differs?
      @request_differs
    end
  end

  # How long the creating request's signature is kept under its key. Once
  # the transfer is edited, a replay of that request no longer matches the
  # saved entries, and a request matching the edited transfer is not the
  # creating one; the signature tells both apart, so the replay is answered
  # with the transfer instead of a stale-form error whose redrawn form (with
  # a fresh key) would create a second transfer. After it expires the saved
  # entries are compared instead.
  REQUEST_SIGNATURE_TTL = 1.day

  def initialize(family:, source_account_id:, destination_account_id:, date:, amount:, exchange_rate: nil, source_fee_amount: nil, destination_fee_amount: nil, tag_ids: nil, idempotency_key: nil)
    @family = family
    @source_account = family.accounts.find(source_account_id) # early throw if not found
    @destination_account = family.accounts.find(destination_account_id) # early throw if not found
    # No date means today, decided here; a replay of the same request after
    # midnight still means the transfer it created (see find_existing_transfer).
    @date_given = date.present?
    @date = date.presence || Date.current
    @amount = amount.to_d
    @source_fee_amount = source_fee_amount.to_d
    @destination_fee_amount = destination_fee_amount.to_d
    @tag_ids = Array(tag_ids).reject(&:blank?)
    @idempotency_key = idempotency_key

    if exchange_rate.present?
      rate_value = exchange_rate.to_d
      raise InvalidAmountsError, "exchange_rate must be greater than 0" unless rate_value > 0
      @exchange_rate = rate_value
    else
      @exchange_rate = nil
    end
  end

  def create
    raise InvalidAmountsError, "source_fee_amount must be non-negative" if source_fee_amount.negative?
    raise InvalidAmountsError, "destination_fee_amount must be non-negative" if destination_fee_amount.negative?

    # Sequential double-submit guard: the form was already submitted
    # successfully once (double-click, browser retry, user reopening the
    # dialog after a slow response) and the first request already committed
    # by the time this one runs. Return the existing transfer instead of
    # creating a second, identical one.
    if idempotency_key && (existing_transfer = find_existing_transfer)
      return existing_transfer
    end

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

    remember_request_signature(transfer)
    transfer.sync_account_later

    # After commit, including a caller's own transaction, so a reconcile
    # error can never roll back the transfer. Only the inflow can resolve a
    # transfer pledge.
    GoalPledge::Reconciler.run_after_commit(transfer.inflow_transaction.entry)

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
    raise StaleIdempotencyKeyError.new(request_differs: @request_differs) unless existing_transfer

    existing_transfer
  end

  private
    attr_reader :family, :source_account, :destination_account, :date, :amount, :exchange_rate, :source_fee_amount, :destination_fee_amount, :tag_ids, :idempotency_key

    # Scoped to source_account + idempotency_key so it only ever finds a
    # transfer this same key could plausibly refer to, but the key alone
    # isn't enough: a stale hidden field (Turbo Drive cache, reopened
    # dialog) can resubmit an old key for a request that's since changed
    # destination/amount/date. Verifying those fields against the request
    # keeps a genuinely different transfer from being silently discarded
    # in favor of returning the old one.
    def find_existing_transfer
      transfer = source_account.entries.find_by(idempotency_key: idempotency_key)&.entryable&.transfer
      return nil unless transfer

      # A request without a date asked for "today", which was the creating
      # request's day, not necessarily this one's.
      @date = transfer.outflow_transaction.entry.date unless @date_given

      original_signature = Rails.cache.read(request_signature_cache_key(transfer))
      return transfer if original_signature ? original_signature == request_signature : matches_request?(transfer)

      @request_differs = original_signature.present?
      nil
    end

    def remember_request_signature(transfer)
      return unless idempotency_key

      Rails.cache.write(request_signature_cache_key(transfer), request_signature, expires_in: REQUEST_SIGNATURE_TTL)
    end

    # Per transfer, not only per key: a key outlives an unlinked transfer
    # (its entries' keys are cleared) and can create another, whose retry
    # must be judged by its own request, never the old one's. Until its own
    # signature is written, a retry is matched against what it persisted.
    def request_signature_cache_key(transfer)
      "transfer_creator/request_signature/#{source_account.id}/#{idempotency_key}/#{transfer.id}"
    end

    # Amounts in exponent notation: Active Support makes BigDecimal#to_s
    # plain, which writes a rate like 1e1000000000 out as a billion digits.
    def request_signature
      Digest::SHA256.hexdigest([
        source_account.id, destination_account.id, @date_given ? date.iso8601 : "today",
        amount, exchange_rate, source_fee_amount, destination_fee_amount,
        tag_ids.map(&:to_s).uniq.sort.join(",")
      ].map { |value| value.is_a?(BigDecimal) ? value.to_s("E") : value.to_s }.join("|"))
    end

    # Compares against every persisted effect of #create, not just accounts
    # and date/amount - a retry with the same key but a different
    # exchange_rate or fee would otherwise be reported as "success" while
    # silently keeping the old inflow amount and fee entries.
    #
    # inflow_converted_amount re-applies the current request's exchange_rate
    # (or re-fetches the rate for the same date, which is cached/stable) to
    # compare against what's actually persisted, rather than trying to
    # recover the original request's exchange_rate from stored state (it
    # isn't persisted anywhere - only its effect on the inflow amount is).
    # A rate that's no longer available on retry means this isn't a
    # same-request retry either, so treat that as a mismatch too and let the
    # normal create path surface the real Money::ConversionError.
    def matches_request?(transfer)
      outflow_entry = transfer.outflow_transaction.entry
      inflow_entry = transfer.inflow_transaction.entry

      outflow_entry.account_id == source_account.id &&
        inflow_entry.account_id == destination_account.id &&
        outflow_entry.date == date &&
        outflow_entry.amount == as_persisted(amount) &&
        inflow_entry.amount == as_persisted(inflow_converted_amount * -1) &&
        transfer.derived_source_fee_amount == as_persisted(source_fee_amount) &&
        transfer.derived_destination_fee_amount == as_persisted(destination_fee_amount)
    rescue Money::ConversionError
      false
    end

    # The request's amounts as the entries column stores them (scale 4):
    # 100.01 at a rate of 1.0857 is 108.580857 in the request but 108.5809
    # once saved, and an identical retry must still match.
    def as_persisted(value)
      value.to_d.round(Entry.columns_hash["amount"].scale || 4)
    end

    # Every leg gets a role-specific suffix except the outflow (find_existing_transfer
    # looks it up by the bare key). This matters because the unique index is
    # scoped per account_id, and the form doesn't prevent selecting the same
    # account as both source and destination - without distinct suffixes,
    # the inflow (and a fee leg sharing its primary leg's account) would
    # collide with another leg under that same account instead of with a
    # genuine duplicate submission. Deliberately its own column, not
    # external_id/source - see
    # db/migrate/20260902180400_add_idempotency_key_to_entries.rb for why
    # reusing those provider-linkage fields here would be wrong.
    def entry_idempotency_attrs(leg: :outflow)
      return {} unless idempotency_key

      key = leg == :outflow ? idempotency_key : "#{idempotency_key}-#{leg}"
      { idempotency_key: key }
    end

    def apply_tags!(transfer)
      resolved_ids = family.tags.where(id: tag_ids).pluck(:id)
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

      net_inflow = inflow_converted_amount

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
      fee_category = find_or_create_fees_category(source_account.family)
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
      fee_category = find_or_create_fees_category(destination_account.family)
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

    def find_or_create_fees_category(family)
      family.categories.find_or_create_by!(name: I18n.t("models.category.defaults.fees"))
    end

    def inflow_converted_amount
      Money.new(amount.abs, source_account.currency)
           .exchange_to(
             destination_account.currency,
             date: date,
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
