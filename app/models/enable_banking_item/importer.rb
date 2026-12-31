class EnableBankingItem::Importer
  include CurrencyNormalizable

  # Maximum number of pagination requests to prevent infinite loops
  # Enable Banking typically returns ~100 transactions per page, so 100 pages = ~10,000 transactions
  MAX_PAGINATION_PAGES = 100

  # A first fetch with strategy=longest can span many years, and Enable Banking
  # says it may return empty pages with a continuation key, so it gets a larger
  # budget. Hitting the cap keeps the partial result and reports the fetch as
  # truncated (see fetch_and_store_transactions).
  MAX_LONGEST_PAGINATION_PAGES = 1000

  # Under PSD2, access without a fresh SCA covers the last 90 days, and some
  # ASPSPs reject a date_from at exactly 90 days. The newest stored row only
  # pulls an incremental fetch back this far, the same 89 days the provider's
  # WRONG_TRANSACTIONS_PERIOD fallback starts with (see
  # incremental_sync_start_date).
  STORED_ROW_LOOKBACK_LIMIT = Provider::EnableBanking::FALLBACK_TRANSACTIONS_DATE_FROM_DAYS.first.days

  # A full-history request (set by complete_authorization) is acted on by syncs
  # for this long, then dropped even if a fetch kept failing. Enable Banking
  # says full history is typically only available for about an hour after
  # authorization (Revolut: 5 minutes), so later retries would not get more.
  FULL_HISTORY_REQUEST_WINDOW = 1.hour

  # Raw transactions stored by an early fetch are deleted if the account is
  # still not linked this long after that fetch.
  UNLINKED_TRANSACTIONS_RETENTION = 7.days

  # How far back a pending (PDNG) fetch asks for. Card holds live for a few
  # days, and a hold placed yesterday is still active today, so the window is a
  # fixed recent span rather than the incremental booked cutoff. Asking for
  # more would only return rows the ASPSP has already booked.
  PENDING_LOOKBACK = 30.days

  # Prefer booked ledger balances for net worth/current_balance. Available balances
  # can include an arranged overdraft facility for some ASPSPs (for example CGD PT),
  # so they are only a last-resort fallback.
  #
  # OPBD/PRCD rank above XPCD despite being period-boundary snapshots (opening of
  # the current period / closing of the previous one) rather than "instant" values:
  # this mirrors CLBD outranking ITBD above, a reconciled booked figure is trusted
  # over one that includes unconfirmed pending activity, even if it's up to a day
  # older. That trade-off assumes the staleness is bounded to about a day, so
  # select_current_balance below guards it with the optional `reference_date` field
  # (see PERIOD_BOUNDARY_TYPES): if the same response also carries a materially
  # newer ITBD/XPCD/CLAV/ITAV, the fresher one wins instead. CLBD gets the same
  # guard: Commerzbank DE keeps it at the last closed business day while ITAV/XPCD
  # already include the day's bookings.
  BALANCE_TYPE_PRIORITY = %w[
    CLBD closingBooked
    ITBD interimBooked
    OPBD openingBooked
    PRCD previouslyClosedBooked
    XPCD expected
    CLAV closingAvailable
    ITAV interimAvailable
  ].freeze

  # With "Balance is available credit" on for a credit card, the bank's figure
  # is the available credit, so available types come first. Some cards report
  # the credit limit as the booked balance (mBank PL: ITBD = limit, ITAV =
  # available credit). XPCD (expected) keeps its place after the booked types:
  # it is a projected booked balance, not an available-credit figure.
  AVAILABLE_CREDIT_BALANCE_TYPE_PRIORITY = (%w[
    CLAV closingAvailable
    ITAV interimAvailable
  ] + BALANCE_TYPE_PRIORITY).uniq.freeze

  PERIOD_BOUNDARY_TYPES = %w[clbd closingbooked opbd openingbooked prcd previouslyclosedbooked].freeze

  # Only these types may outrank OPBD/PRCD on freshness (see fresher_balance) —
  # the same accounting-semantics exclusion as BALANCE_TYPE_PRIORITY itself, so a
  # forward-looking FWAV or an informational INFO/OTHR can't override a legitimate
  # booked figure just by carrying a later reference_date. Compared against an
  # already-normalized balance_type (see normalize_balance_type), so both ISO
  # codes and Enable Banking's descriptive spellings are listed here pre-normalized,
  # mirroring BALANCE_TYPE_PRIORITY's own XPCD/CLAV/ITAV entries above.
  FRESHNESS_BALANCE_TYPES = %w[itbd interimbooked xpcd expected clav closingavailable itav interimavailable].freeze

  # A stale CLBD may also be replaced by a newer OPBD/PRCD. Ordered like
  # BALANCE_TYPE_PRIORITY, which decides between same-day candidates.
  CLOSING_BOOKED_FRESHNESS_TYPES = (%w[itbd interimbooked opbd openingbooked prcd previouslyclosedbooked] + FRESHNESS_BALANCE_TYPES).uniq.freeze

  # On a credit card read as debt, these report remaining credit, so they can't
  # replace a booked balance on freshness.
  AVAILABLE_FRESHNESS_TYPES = %w[clav closingavailable itav interimavailable].freeze

  # Balances that already count pending transactions. Sure keeps pending entries
  # out of balance history, so the pending amounts are added back before such a
  # balance becomes the current anchor (see pending_balance_adjustment). An
  # interim available balance deducts authorised card payments and other holds,
  # but not pending incoming money: Revolut reports only ITAV, and it counts its
  # pending card payments. Expected balances count pending items in both
  # directions. A closing available balance (CLAV) is left out: it can be as of
  # the previous close, before today's authorisations.
  # Pre-normalized like FRESHNESS_BALANCE_TYPES.
  AVAILABLE_BALANCE_TYPES = %w[itav interimavailable].freeze
  EXPECTED_BALANCE_TYPES = %w[xpcd expected].freeze

  # Two same-type balances within this distance of each other (or of an expected
  # value) are treated as equal when breaking a tie (see resolve_same_type_balances).
  BALANCE_TIEBREAK_TOLERANCE = BigDecimal("0.01")

  # Tiebreak stages backed by evidence rather than a heuristic. A balance chosen
  # this way (or without any tiebreak) is stored as balance_evidence_verified;
  # the processor promotes that to balance_verified only once the balance has
  # been written as the anchor, which lets the next sync trust that anchor.
  VERIFIED_TIEBREAK_STAGES = %i[last_committed_transaction credit_limit anchor].freeze

  NETWORK_ERRORS = [
    ::SocketError,
    ::Errno::ECONNREFUSED,
    ::Timeout::Error,
    ::Net::ReadTimeout,
    ::Net::OpenTimeout
  ].freeze

  attr_reader :enable_banking_item, :enable_banking_provider

  def initialize(enable_banking_item, enable_banking_provider:)
    @enable_banking_item = enable_banking_item
    @enable_banking_provider = enable_banking_provider
  end

  def import
    unless enable_banking_item.session_valid?
      enable_banking_item.update!(status: :requires_update)
      return { success: false, error: I18n.t("enable_banking_items.errors.session_invalid"), accounts_updated: 0, transactions_imported: 0 }
    end

    session_data = fetch_session_data
    unless session_data
      error_msg = @session_error || I18n.t("enable_banking_items.errors.unexpected")
      return { success: false, error: error_msg, accounts_updated: 0, transactions_imported: 0 }
    end

    # Store raw payload
    begin
      enable_banking_item.upsert_enable_banking_snapshot!(session_data)
    rescue => e
      Rails.logger.error "EnableBankingItem::Importer - Failed to store session snapshot: #{e.message}"
    end

    sync_uids_from_accounts_data(session_data[:accounts])

    # Before the linked accounts, so the early fetch runs as soon after the
    # authorization as possible. The syncer purges stale early rows first.
    @early_fetch_truncated = 0
    handle_full_history_request

    # Update accounts from session
    accounts_updated = 0
    accounts_failed = 0

    if session_data[:accounts].present?
      existing_uids = enable_banking_item.enable_banking_accounts
                                         .joins(:account_provider)
                                         .pluck(:uid)
                                         .map(&:to_s)

      # Enable Banking API returns accounts as an array of UIDs (strings) in the session response
      # We need to handle both array of strings and array of hashes
      session_data[:accounts].each do |account_data|
        # Handle both string UIDs and hash objects
        # Use identification_hash as the stable identifier across sessions
        uid = if account_data.is_a?(String)
          account_data
        elsif account_data.is_a?(Hash)
          (account_data[:identification_hash] || account_data[:uid] || account_data["identification_hash"] || account_data["uid"])&.to_s
        else
          nil
        end

        next unless uid.present?

        # Only update if this account was previously linked
        next unless existing_uids.include?(uid)

        begin
          # For string UIDs, we don't have account data to update - skip the import_account call
          # The account data will be fetched via balances/transactions endpoints
          if account_data.is_a?(Hash)
            import_account(account_data)
            accounts_updated += 1
          end
        rescue => e
          accounts_failed += 1
          @sync_error = promote_session_invalid(@sync_error, handle_sync_error(e))
          Rails.logger.error "EnableBankingItem::Importer - Failed to update account #{uid}: #{e.message}"
        end
      end
    end

    # Fetch balances and transactions for linked accounts. Balance refreshes are
    # best-effort: a balance endpoint failure should keep the previous balance and
    # must not prevent transaction sync for the same account.
    transactions_imported = 0
    transactions_failed = 0
    transactions_truncated = 0
    balances_failed = 0

    linked_accounts_query = enable_banking_item.enable_banking_accounts.joins(:account_provider).joins(:account).merge(Account.visible)

    linked_accounts_query.each do |enable_banking_account|
      begin
        result = fetch_and_store_transactions(enable_banking_account)
        if result[:success]
          transactions_imported += result[:transactions_count]
          transactions_truncated += 1 if result[:truncated]
        else
          transactions_failed += 1
          @sync_error = promote_session_invalid(@sync_error, result[:error])
        end
      rescue => e
        transactions_failed += 1
        @sync_error = promote_session_invalid(@sync_error, handle_sync_error(e))
        Rails.logger.error "EnableBankingItem::Importer - Failed to process account #{enable_banking_account.uid}: #{e.message}"
      end

      # Runs after the transaction fetch so a same-type balance tie can be checked
      # against this sync's booked transactions (see resolve_same_type_balances),
      # and in its own rescue so a failed transaction fetch never skips it.
      begin
        balances_failed += 1 unless fetch_and_update_balance(enable_banking_account)
      rescue => e
        balances_failed += 1
        @sync_error = promote_session_invalid(@sync_error, handle_sync_error(e))
        Rails.logger.error "EnableBankingItem::Importer - Failed to update balance for account #{enable_banking_account.uid}: #{e.message}"
      end
    end

    # An authorization that completed while this sync ran reuses it instead
    # of starting another one, so its request is handled here.
    handle_full_history_request if newer_full_history_request?

    result = {
      success: accounts_failed == 0 && transactions_failed == 0,
      accounts_updated: accounts_updated,
      accounts_failed: accounts_failed,
      transactions_imported: transactions_imported,
      transactions_failed: transactions_failed,
      balances_failed: balances_failed,
      transactions_truncated: transactions_truncated + @early_fetch_truncated
    }

    result[:error] = @sync_error || I18n.t("enable_banking_items.errors.unexpected") if !result[:success]
    result
  end

  # Raw transactions stored by an early fetch are deleted if the account is
  # still unlinked UNLINKED_TRANSACTIONS_RETENTION later (skipped in setup,
  # or setup never finished). Processing a linked account clears
  # early_fetched_at, so rows of an account that was linked and later
  # unlinked are kept, and a relink stays incremental. The syncer runs it at
  # the start of every sync, before the early fetch, so a payload fetched in
  # that sync is never deleted.
  def purge_stale_unlinked_transactions
    # A linked account keeps its rows even if no sync has processed it yet.
    # An account being deleted keeps the flag, so its rows are purged once it is unlinked.
    enable_banking_item.enable_banking_accounts.joins(:account)
                       .where.not(accounts: { status: "pending_deletion" })
                       .where.not(early_fetched_at: nil).update_all(early_fetched_at: nil)
    unlinked_accounts.where(enable_banking_accounts: { early_fetched_at: ...UNLINKED_TRANSACTIONS_RETENTION.ago })
                     .update_all(raw_transactions_payload: nil, early_fetched_at: nil)
  rescue => e
    Rails.logger.warn "EnableBankingItem::Importer - Failed to purge unlinked account transactions: #{e.message}"
    # Raw rows stay past their retention until a later sync purges them; show
    # that in /settings/debug. The sync carries on.
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "warn",
      message: "Enable Banking purge of stale early-fetched transactions failed; unlinked accounts keep their raw transactions until a later sync succeeds",
      source: self.class.name,
      provider_key: "enable_banking",
      # An id, resolved inside capture's own rescue: the database may be what failed.
      family_id: enable_banking_item.family_id,
      metadata: {
        enable_banking_item_id: enable_banking_item.id,
        retention_days: UNLINKED_TRANSACTIONS_RETENTION.in_days.to_i,
        error_class: e.class.name,
        error_message: e.message.to_s.truncate(500)
      }
    )
  end

  private

    # @param session_level [Boolean] true only for the top-level GET /sessions call.
    #   A session-level 401/404 means the consent is genuinely dead and the user
    #   must re-authorize. Per-account 401/404 (a stale account UID, a transient
    #   hiccup on one account) must NOT mark the whole connection requires_update —
    #   doing so is what made every sync report "session expired". Those are recorded
    #   as ordinary sync errors and retried on the next sync.
    def handle_sync_error(exception, session_level: false)
      # Check the underlying cause first, then the exception itself
      exceptions = [ exception.cause, exception ].compact

      provider_error = exceptions.find { |ex| ex.is_a?(Provider::EnableBanking::EnableBankingError) }

      # Handle session expiration status update (session-level failures only)
      if session_level && provider_error && [ :unauthorized, :not_found ].include?(provider_error.error_type)
        enable_banking_item.update!(status: :requires_update)
        return I18n.t("enable_banking_items.errors.session_invalid")
      end

      is_network_error = exceptions.any? do |ex|
        NETWORK_ERRORS.any? { |err| ex.is_a?(err) } ||
          (ex.is_a?(Provider::EnableBanking::EnableBankingError) && [ :request_failed, :timeout ].include?(ex.error_type))
      end

      if is_network_error
        I18n.t("enable_banking_items.errors.network_unreachable")
      elsif provider_error
        I18n.t("enable_banking_items.errors.api_error")
      else
        I18n.t("enable_banking_items.errors.unexpected")
      end
    end

    def fetch_session_data
      session_data = enable_banking_provider.get_session(session_id: enable_banking_item.session_id)
      # Keep the local expiry in sync with the authoritative value from the API so
      # session_valid? doesn't drift (premature "expired" or stale "still valid").
      enable_banking_item.reconcile_session_expiry!(session_data)
      session_data
    rescue Provider::EnableBanking::EnableBankingError => e
      Rails.logger.error "EnableBankingItem::Importer - Enable Banking API error: #{e.message}"
      @session_error = handle_sync_error(e, session_level: true)
      nil
    rescue => e
      Rails.logger.error "EnableBankingItem::Importer - Unexpected error fetching session: #{e.class} - #{e.message}"
      @session_error = handle_sync_error(e, session_level: true)
      nil
    end

    def import_account(account_data)
      # Use identification_hash as the stable identifier across sessions
      uid = account_data[:identification_hash] || account_data[:uid]

      enable_banking_account = find_enable_banking_account_by_hash(uid)
      return unless enable_banking_account

      enable_banking_account.upsert_enable_banking_snapshot!(account_data)
      enable_banking_account.save!
    end

    def fetch_and_update_balance(enable_banking_account)
      balance_data = enable_banking_provider.get_account_balances(
        account_id: enable_banking_account.api_account_id,
        psu_headers: enable_banking_item.build_psu_headers
      ).with_indifferent_access

      # Enable Banking returns an array of balances. Use booked ledger balances for
      # current_balance/net worth before considering available balances. Available
      # balances can include arranged overdraft facilities and overstate cash.
      balances = Array(balance_data[:balances]).map { |balance| balance.with_indifferent_access }

      if balances.empty?
        mark_balance_unavailable(enable_banking_account)
        return false
      end

      currency, kept, skipped = split_balances_by_currency(balances, enable_banking_account)
      balance, tiebreak_stage = select_current_balance(
        kept, enable_banking_account, prefer_available: prefer_available_balance?(enable_banking_account)
      )

      unless balance.present?
        mark_balance_unavailable(enable_banking_account)
        return false
      end

      amount = balance.dig(:balance_amount, :amount) || balance[:amount]

      unless amount.present?
        mark_balance_unavailable(enable_banking_account)
        return false
      end

      indicator = balance[:credit_debit_indicator].to_s.upcase
      parsed_amount = amount.to_d

      # Enable Banking uses positive amounts for both credit and debit.
      # DBIT indicates a negative balance (money owed/withdrawn).
      parsed_amount = -parsed_amount if indicator == "DBIT"

      # Without this sync's pending rows a pending-inclusive balance cannot be
      # made posted-only. Storing the bank's figure would replace a correct
      # anchor and, the next day, leave it behind as a waypoint that includes
      # pending, so the previous anchor is kept until a sync gets both.
      if pending_adjustment_unknown?(enable_banking_account, balance)
        Rails.logger.warn "EnableBankingItem::Importer - Keeping the previous balance for account #{enable_banking_account.uid}: the transaction fetch failed, so the pending payments in its #{balance[:balance_type]} balance are unknown"
        mark_balance_unavailable(enable_banking_account)
        return false
      end

      # pending_total is what the processor checks before the anchor becomes a
      # waypoint: the size of every pending row returned in the balance's
      # currency, counted or not. Inflows an available balance leaves out still
      # move the posted balance once they book, and an inflow and an outflow that
      # cancel out still count. nil when the pending rows are not known,
      # including when the ASPSP rejected the PDNG request or a transaction
      # fetch stopped before its last page: the rows returned are still added
      # back, but others may be missing.
      pending_flows = pending_balance_flows(enable_banking_account, balance, counted_only: false)
      pending_total = pending_flows&.sum(BigDecimal("0"), &:abs)
      # Such a balance is not vouched for either, so the next sync's tiebreak
      # does not start from it (see balance_by_anchor).
      pending_unknown = pending_adjusted?(enable_banking_account, balance) && pending_set_incomplete.include?(enable_banking_account.id)
      pending_total = nil if pending_unknown

      current_balance = parsed_amount + pending_balance_adjustment(enable_banking_account, balance).to_d

      # Skipped when the account was unlinked and ignored during the fetch.
      written = enable_banking_account.write_unless_ignored do
        enable_banking_account.update!(
          current_balance: current_balance,
          pending_total: pending_total,
          currency: balance_currency(balance) || enable_banking_account.currency,
          balance_evidence_verified: !pending_unknown && (tiebreak_stage.nil? || VERIFIED_TIEBREAK_STAGES.include?(tiebreak_stage))
        )
      end
      # Only now is the chosen-currency balance known to be the one in use.
      capture_skipped_currency_balances(enable_banking_account, currency, skipped) if written

      cache_credit_card_limit!(enable_banking_account, kept) if written

      true
    rescue Provider::EnableBanking::EnableBankingError => e
      @sync_error = promote_session_invalid(@sync_error, handle_sync_error(e))
      Rails.logger.error "EnableBankingItem::Importer - Error fetching balance for account #{enable_banking_account.uid}: #{e.message}"
      capture_balance_sync_error(enable_banking_account, e)
      mark_balance_unavailable(enable_banking_account)
      false
    rescue => e
      @sync_error = promote_session_invalid(@sync_error, handle_sync_error(e))
      Rails.logger.error "EnableBankingItem::Importer - Unexpected error fetching balance for account #{enable_banking_account.uid}: #{e.class} - #{e.message}"
      capture_balance_sync_error(enable_banking_account, e)
      mark_balance_unavailable(enable_banking_account)
      false
    end

    def cache_credit_card_limit!(enable_banking_account, balances)
      account = enable_banking_account.current_account
      return unless account&.accountable_type == "CreditCard"
      return if enable_banking_account.treat_balance_as_available_credit?
      return if enable_banking_account.credit_limit&.positive?

      credit_limit = matching_credit_card_limit(enable_banking_account, balances)
      return unless credit_limit&.positive?

      card = account.accountable
      interim = interim_credit_card_limit_pair?(enable_banking_account, balances)
      # Re-read the manual lock under the row lock before enriching: the card
      # can be edited between the checks above and the write, and the inference
      # must not overwrite a limit the user just entered and locked.
      card.with_lock do
        existing = card.credit_limit
        # An interim available balance can omit holds the bank nets out, which
        # would understate the limit. Do not let an interim pair lower a limit
        # already stored; closing pairs remain free to revise it either way.
        next if interim && existing.present? && existing.positive? && credit_limit < existing

        card.enrich_attribute(:credit_limit, credit_limit, source: "enable_banking")
      end
    end

    def matching_credit_card_limit(enable_banking_account, balances)
      booked, available, = matching_credit_card_balance_pair(balances, enable_banking_account)
      return if booked.blank? || available.blank?

      remaining = signed_balance_amount(available)
      return if remaining.nil? || remaining < 0

      # The booked balance's sign cannot distinguish an overpaid card (CRDT)
      # from card debt a bank reports without a debit sign. The processor
      # treats card balances as absolute debt, so a positive booked balance
      # cannot be subtracted without risking a limit that is too low; abstain.
      booked_balance = signed_balance_amount(booked)
      return if booked_balance.nil? || booked_balance.positive?

      # Some banks floor available credit at zero for both maxed-out and
      # over-limit cards. Treating zero as exact remaining credit would turn an
      # over-limit balance into an inflated limit and hide the overage.
      return if remaining.zero?

      pending_holds = pending_card_holds(enable_banking_account, available, booked)
      return if pending_holds.nil?

      remaining - booked_balance + pending_holds
    end

    # Find a date-and-currency-matching pair before applying type priority, so
    # a stale CLBD or CLAV cannot hide a valid interim pair. Only
    # observation-aligned pairs qualify — closing with closing, interim with
    # interim — because a closing balance describes the close and an interim
    # one a moment during the day, so a shared reference date alone does not
    # make them the same observation. When both kinds match, prefer the fresher
    # reference date; on the same date, prefer closing.
    def matching_credit_card_balance_pair(balances, enable_banking_account)
      pairs = [
        [ %w[clbd closingbooked], %w[clav closingavailable], false ],
        [ %w[itbd interimbooked], %w[itav interimavailable], true ]
      ]

      candidates = []
      pairs.each do |booked_types, available_types, interim|
        all_booked = booked_types.flat_map { |booked_type| balances.select { |booked| normalize_balance_type(booked[:balance_type]) == booked_type } }
        all_booked.group_by { |booked| booked[:reference_date].to_s }.each do |date, booked_group|
          next if date.blank?

          booked_candidates = booked_group.select do |booked|
            available_types.any? do |available_type|
              balances.any? do |candidate|
                normalize_balance_type(candidate[:balance_type]) == available_type &&
                  matching_balance_observation?(booked, candidate)
              end
            end
          end
          booked = resolve_credit_card_limit_balance(booked_candidates, enable_banking_account)
          next unless booked

          available_candidates = available_types.flat_map do |available_type|
            balances.select do |candidate|
              normalize_balance_type(candidate[:balance_type]) == available_type &&
                matching_balance_observation?(booked, candidate)
            end
          end
          available = resolve_credit_card_limit_balance(available_candidates, enable_banking_account)
          next unless available

          candidates << [ booked, available, interim ]
        end
      end

      candidates.max_by do |booked, _available, interim|
        [ booked[:reference_date].to_s, interim ? 0 : 1 ]
      end
    end

    # Use the same same-type tiebreak as the stored balance so the inferred
    # limit is computed from the row the sync selected. When same-type rows
    # disagree and no evidence chooses between them, abstain rather than let
    # response order decide.
    def resolve_credit_card_limit_balance(candidates, enable_banking_account)
      return nil if candidates.empty?
      return candidates.first if candidates.one?

      balance, stage = resolve_same_type_balances(candidates, enable_banking_account)
      return nil if stage == :first && candidates.map { |candidate| signed_balance_amount(candidate) }.uniq.size > 1

      balance
    end

    def interim_credit_card_limit_pair?(enable_banking_account, balances)
      matching_credit_card_balance_pair(balances, enable_banking_account)&.last == true
    end

    # An interim available balance (ITAV) nets out pending card authorisations
    # and other holds, so adding those back recovers the card's real limit.
    # Closing available balances (CLAV) do not deduct holds. nil when the holds
    # are unknown, because inferring from a net figure would understate capacity.
    def pending_card_holds(enable_banking_account, balance, booked_balance)
      return BigDecimal("0") unless AVAILABLE_BALANCE_TYPES.include?(normalize_balance_type(balance[:balance_type]))
      return nil unless include_pending?
      # A rejected PDNG request or a truncated transaction fetch leaves only a
      # partial set of holds, so its sum cannot be trusted to reconstruct the
      # limit.
      return nil if pending_set_incomplete.include?(enable_banking_account.id)

      # Deduplication may have collapsed two identical pending holds into one
      # row, which would understate the holds added back below. A redelivered
      # copy looks the same as a second real hold, so abstain rather than guess.
      return nil if pending_dedup_collapsed.include?(enable_banking_account.id)

      rows = pending_rows_by_account[enable_banking_account.id]
      return nil if rows.nil?

      currency = balance_currency(balance) || enable_banking_account.currency
      eligible_amounts = []
      rows.each do |tx|
        tx_currency = parse_currency(tx.dig(:transaction_amount, :currency)) || parse_currency(tx[:currency])
        next unless currency.nil? || tx_currency.nil? || tx_currency == currency

        # A hold that arrives on or after the available balance observation is
        # not reflected in that balance, so adding it back would overstate the
        # limit. Defer inference unless the hold predates availability.
        tx_date = parse_reference_date(tx[:booking_date] || tx[:value_date] || tx[:transaction_date])
        available_date = parse_reference_date(balance[:reference_date])
        return nil if tx_date && available_date && tx_date >= available_date

        amount = pending_flow_amount(tx)
        return nil if amount.nil?

        eligible_amounts << amount
      end

      holds = eligible_amounts.select(&:positive?)

      # A hold that settles, is released, or arrives between the pending fetch
      # and the balance fetch makes the pending snapshot stale: the booked
      # balance can already include a settled hold, the available balance can
      # already reflect a released hold, or an empty snapshot can miss a new
      # hold. Only add holds back when both balance observations show no change
      # after the pending snapshot.
      return nil unless pending_observation_consistent?(enable_banking_account, booked_balance)
      return nil unless pending_observation_consistent?(enable_banking_account, balance)

      return BigDecimal("0") if holds.empty?

      holds.sum(BigDecimal("0"))
    end

    # The held rows come from a fetch that runs before the balance fetch. A
    # balance observation is only comparable to that snapshot when its last
    # change is no newer than the snapshot; without a timestamp the
    # consistency cannot be shown.
    def pending_observation_consistent?(enable_banking_account, balance_observation)
      observed_at = pending_observation_at_by_account[enable_banking_account.id]
      return false if observed_at.nil?

      last_change = parse_balance_timestamp(balance_observation[:last_change_date_time])
      return false if last_change.nil?

      last_change <= observed_at
    end

    def pending_observation_at_by_account
      @pending_observation_at_by_account ||= {}
    end

    def matching_balance_observation?(booked, available)
      return false if booked[:reference_date].blank? || available[:reference_date].blank?
      return false if balance_currency(booked).blank? || balance_currency(booked) != balance_currency(available)

      booked[:reference_date].to_s == available[:reference_date].to_s
    end

    # Multi-currency wallets such as PayPal report one balance per currency
    # under the same balance type (EUR, CAD, USD, ...). Keep the balances in
    # the currency the accounts endpoint reports for the account, else in the
    # first currency listed, which is the wallet's primary one. Otherwise
    # the same-type tiebreak would choose between currencies, so an empty
    # USD balance replaced the EUR one and switched the account to USD.
    # Returns the chosen currency, the balances in it and the ones left out.
    def split_balances_by_currency(balances, enable_banking_account)
      currencies = balances.filter_map { |balance| balance_currency(balance) }.uniq
      return [ currencies.first, balances, [] ] if currencies.size <= 1

      account_currency = snapshot_currency(enable_banking_account)
      currency = currencies.include?(account_currency) ? account_currency : currencies.first
      kept, skipped = balances.partition { |balance| balance_currency(balance) == currency }
      [ currency, kept, skipped ]
    end

    def balance_currency(balance)
      parse_currency(balance.dig(:balance_amount, :currency) || balance[:currency])
    end

    # Read from the raw snapshot, not the stored column: the stored currency
    # may already be the wrong one picked from a multi-currency response.
    # PayPal reports XXX (no currency) for the wallet; parse_currency turns
    # that into nil, so the first listed currency is used.
    def snapshot_currency(enable_banking_account)
      payload = enable_banking_account.raw_payload
      parse_currency(payload.with_indifferent_access[:currency]) if payload.is_a?(Hash)
    end

    # A non-zero balance in another currency is money the account leaves out;
    # make that visible to support instead of dropping it silently.
    def capture_skipped_currency_balances(enable_banking_account, currency, skipped)
      funded = skipped.filter_map do |balance|
        amount = balance.dig(:balance_amount, :amount) || balance[:amount]
        next if amount.blank? || amount.to_d.zero?

        { currency: balance_currency(balance), balance_type: balance[:balance_type], amount: amount.to_s }
      end
      return if funded.empty?

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "info",
        message: "Enable Banking account holds balances in other currencies; only the #{currency} balance is used",
        source: self.class.name,
        provider_key: "enable_banking",
        family: enable_banking_item.family,
        account_provider: enable_banking_account.account_provider,
        metadata: {
          enable_banking_item_id: enable_banking_item.id,
          enable_banking_account_id: enable_banking_account.id,
          uid: enable_banking_account.uid,
          currency: currency,
          other_balances: funded
        }
      )
    end

    def pending_rows_by_account
      @pending_rows_by_account ||= {}
    end

    # Balance history is built from posted entries only (pending ones are
    # excluded from balance flows), so the current anchor has to be a posted-only
    # figure too. Returns what to add to an interim available or expected
    # balance to get there (see pending_balance_flows).
    def pending_balance_adjustment(enable_banking_account, balance)
      pending_balance_flows(enable_banking_account, balance)&.sum(BigDecimal("0"))
    end

    # The pending rows this sync's transaction fetch returned that the balance
    # counts (or, with counted_only: false, all of them in its currency), with
    # the sign their entries get (see pending_flow_amount). A pending outflow
    # adds its amount back. A pending inflow subtracts it, for expected balances
    # only. Empty for a balance that does not count pending:
    # booked balances and liability accounts. nil when it does but the pending
    # rows are not fetched, with pending sync off (see pending_adjustment_unknown?
    # for a failed transaction fetch).
    def pending_balance_flows(enable_banking_account, balance, counted_only: true)
      return [] unless pending_adjusted?(enable_banking_account, balance)
      return nil unless include_pending?

      # The currency the balance is stored in, and each row's entry is recorded
      # in (see EnableBankingEntry::Processor#currency).
      currency = balance_currency(balance) || enable_banking_account.currency
      flows = pending_rows_by_account[enable_banking_account.id].to_a.filter_map do |tx|
        tx_currency = parse_currency(tx.dig(:transaction_amount, :currency)) || parse_currency(tx[:currency])
        next unless currency.nil? || tx_currency.nil? || tx_currency == currency

        pending_flow_amount(tx)
      end
      return flows unless counted_only && AVAILABLE_BALANCE_TYPES.include?(normalize_balance_type(balance[:balance_type]))

      flows.select(&:positive?)
    end

    # True when the balance would be adjusted but this sync has no pending rows
    # to adjust it with, because its transaction fetch did not succeed. With
    # pending sync off the rows are never fetched, so the bank's figure is used.
    def pending_adjustment_unknown?(enable_banking_account, balance)
      include_pending? &&
        pending_adjusted?(enable_banking_account, balance) &&
        !pending_rows_by_account.key?(enable_banking_account.id)
    end

    # An interim available or expected balance of an asset account.
    def pending_adjusted?(enable_banking_account, balance)
      pending_adjusted_type?(balance) &&
        enable_banking_account.current_account&.accountable&.classification == "asset"
    end

    def pending_adjusted_type?(balance)
      type = normalize_balance_type(balance[:balance_type])
      AVAILABLE_BALANCE_TYPES.include?(type) || EXPECTED_BALANCE_TYPES.include?(type)
    end

    # The amount a pending row's entry gets (EnableBankingEntry::Processor#amount_value):
    # outflows positive, inflows negative. An unidentified card hold is an
    # outflow even when the ASPSP labels it CRDT.
    def pending_flow_amount(tx)
      amount = signed_transaction_amount(tx)
      return amount unless amount && EnableBankingEntry::Processor.unidentified_hold?(tx)

      amount.abs
    end

    # The flag only changes how a credit card's balance is read (see
    # EnableBankingAccount::Processor#process_account!), so any other linked
    # account stays booked-first even if the flag is still set from an earlier link.
    def prefer_available_balance?(enable_banking_account)
      enable_banking_account.treat_balance_as_available_credit? &&
        enable_banking_account.current_account&.accountable_type == "CreditCard"
    end

    # Returns [balance, tiebreak_stage]. tiebreak_stage is nil unless the chosen
    # type was reported more than once (see resolve_same_type_balances).
    def select_current_balance(balances, enable_banking_account, prefer_available: false)
      by_type = balances.group_by { |balance| normalize_balance_type(balance[:balance_type]) }
      priority = prefer_available ? AVAILABLE_CREDIT_BALANCE_TYPE_PRIORITY : BALANCE_TYPE_PRIORITY

      priority.each do |type|
        normalized_type = normalize_balance_type(type)
        candidates = by_type[normalized_type]
        next if candidates.blank?

        if PERIOD_BOUNDARY_TYPES.include?(normalized_type)
          # Checked before the tiebreak, so a tie among OPBD/PRCD entries that a
          # fresher balance replaces anyway is neither resolved nor logged.
          newest = candidates.max_by { |candidate| parse_reference_date(candidate[:reference_date]) || Date.new(0) }
          credit_card_debt = !prefer_available && enable_banking_account.current_account&.accountable_type == "CreditCard"
          fresher = fresher_balance(newest, balances, credit_card_debt: credit_card_debt)
          if fresher
            # fresher_balance takes the first entry of the newest date, so
            # same-type entries of that date go through the same tiebreak.
            # Older entries of that type still make the pick unverified.
            same_type = by_type[normalize_balance_type(fresher[:balance_type])]
            fresher_date = balance_freshness_date(fresher)
            same_day = same_type.select { |candidate| balance_freshness_date(candidate) == fresher_date }
            fresher, fresher_stage = resolve_same_type_balances(same_day, enable_banking_account)
            return [ fresher, same_day.size == same_type.size ? fresher_stage : :fresher ]
          end
        end

        return resolve_same_type_balances(candidates, enable_banking_account)
      end

      # No known type: response order decides, which is no evidence once there
      # is more than one entry.
      [ balances.first, balances.one? ? nil : :first ]
    end

    # Some ASPSPs report the same balance_type twice with different amounts, e.g.
    # two CLBD entries where one includes the arranged overdraft (#3188). Stages,
    # strongest evidence first:
    #   :credit_limit               (depository) gap equals the credit limit; lower wins
    #   :last_committed_transaction candidates point to different bookings; newest wins
    #   :anchor / :anchor_timestamp (depository) matches the previous anchor minus
    #                               booked flows since, if that anchor was verified
    #   :lowest                     (depository) an included overdraft only ever raises it
    #   :first                      (other accounts) first entry in response order
    def resolve_same_type_balances(candidates, enable_banking_account)
      return [ candidates.first, nil ] if candidates.one?

      usable = candidates.select { |balance| signed_balance_amount(balance) }
      return [ candidates.first, nil ] if usable.empty?
      return [ usable.first, nil ] if usable.one?
      # The same amount reported twice is no ambiguity.
      return [ usable.first, nil ] if usable.map { |balance| signed_balance_amount(balance) }.uniq.one?

      balance, stage = tiebreak_same_type_balances(usable, enable_banking_account)
      capture_balance_tiebreak_debug_log(enable_banking_account, candidates, balance, stage)
      [ balance, stage ]
    end

    def tiebreak_same_type_balances(candidates, enable_banking_account)
      account = enable_banking_account.current_account
      depository = account&.accountable_type == "Depository"

      # A gap equal to the arranged overdraft is direct evidence of #3188, so it
      # decides before the booking references, which say nothing about overdrafts.
      if depository
        winner = balance_by_credit_limit(candidates, enable_banking_account)
        return [ winner, :credit_limit ] if winner
      end

      booked = booked_raw_transactions(enable_banking_account)
      winner = balance_by_last_committed_transaction(candidates, booked)
      return [ winner, :last_committed_transaction ] if winner

      return [ candidates.first, :first ] unless depository

      winner, stage = balance_by_anchor(candidates, enable_banking_account, account, booked)
      return [ winner, stage ] if winner

      [ candidates.min_by { |balance| signed_balance_amount(balance) }, :lowest ]
    end

    # last_committed_transaction is the entry_reference of the last booking the
    # balance includes. Only decides when every candidate points to a different,
    # known booking; equal references say nothing about which amount is right.
    def balance_by_last_committed_transaction(candidates, booked)
      references = candidates.map { |balance| balance[:last_committed_transaction].presence }
      return nil if references.any?(&:nil?) || references.uniq.size != references.size

      # A reference reused with different dates cannot say which booking is
      # newer, and this stage counts as verified, so such a reference abstains.
      booking_dates = booked.each_with_object({}) do |tx, dates|
        reference = tx[:entry_reference].presence
        date = raw_transaction_date(tx)
        (dates[reference] ||= Set.new) << date if reference && date
      end

      dates = references.map { |reference| booking_dates[reference] }
      return nil unless dates.all? { |reference_dates| reference_dates&.one? }

      dated = candidates.zip(dates.map(&:first))

      latest = dated.map(&:last).max
      newest = dated.select { |_, date| date == latest }
      newest.one? ? newest.first.first : nil
    end

    # An arranged overdraft counted into one of the balances shifts it up by the
    # credit limit, so a gap matching the limit identifies the lower one as real.
    def balance_by_credit_limit(candidates, enable_banking_account)
      credit_limit = enable_banking_account.credit_limit
      return nil unless credit_limit.present? && credit_limit.positive?

      amounts = candidates.map { |balance| signed_balance_amount(balance) }
      return nil unless ((amounts.max - amounts.min) - credit_limit).abs <= BALANCE_TIEBREAK_TOLERANCE

      candidates.min_by { |balance| signed_balance_amount(balance) }
    end

    # Expected balance = previous anchor minus booked flows since (asset account,
    # positive amount = outflow, mirroring Balance::ForwardCalculator). Skipped
    # unless the current anchor was verified when it was written: an anchor that
    # already came from the wrong candidate would otherwise confirm itself.
    #
    # Bookings dated on the anchor day may or may not be in the anchor (it was
    # taken at some point that day), so the expectation is computed both ways and
    # only an answer both agree on counts.
    #
    # Also skipped when the anchor counted pending rows (anchor_pending_total
    # above zero): one that has since booked dated before the anchor's day is
    # in neither sum, so the expectation would be off by it.
    def balance_by_anchor(candidates, enable_banking_account, account, booked)
      return nil unless enable_banking_account.balance_verified? && account.has_current_anchor?
      return nil unless anchor_written_by_this_link?(account, enable_banking_account)
      return nil if enable_banking_account.anchor_pending_total&.positive?

      anchor_date = account.current_anchor_date
      flows = booked.map { |tx| [ raw_transaction_date(tx), tx ] }
      # A booking without a usable date may fall after the anchor: abstain.
      return nil if flows.any? { |date, _| date.nil? }

      dated = flows.filter_map do |date, tx|
        [ date, signed_transaction_amount(tx) ] if date >= anchor_date && date <= Date.current
      end
      # An unparseable amount makes the expected balance unknowable: abstain.
      return nil if dated.any? { |_, amount| amount.nil? }
      later_flows = dated.sum { |date, amount| date > anchor_date ? amount : 0 }
      all_flows = dated.sum { |_, amount| amount }

      # The anchor is posted-only, the candidates are the bank's figures: the
      # same type, so the same pending adjustment applies to each of them.
      adjustment = pending_balance_adjustment(enable_banking_account, candidates.first).to_d
      # An anchor with an unknown total may be the bank's own figure (written
      # before the upgrade, or with pending sync off), which already deducts
      # pending: the adjustment would count it twice.
      return nil if enable_banking_account.anchor_pending_total.nil? && adjustment.nonzero?

      expected = account.current_anchor_balance - adjustment
      closest = matching_balances(candidates, expected - later_flows)
      return nil if closest.empty?
      return nil unless closest == matching_balances(candidates, expected - all_flows)
      return [ closest.first, :anchor ] if closest.one?

      latest = closest.filter_map { |balance| [ balance, parse_balance_timestamp(balance[:last_change_date_time]) ] }
        .select { |_, time| time }
      return nil unless latest.size == closest.size

      newest_time = latest.map(&:last).max
      newest = latest.select { |_, time| time == newest_time }
      newest.one? ? [ newest.first.first, :anchor_timestamp ] : nil
    end

    # balance_verified lives on the provider account, so after a relink it would
    # otherwise vouch for an anchor the new account got elsewhere.
    def anchor_written_by_this_link?(account, enable_banking_account)
      linked_at = enable_banking_account.account_provider&.created_at
      anchor_written_at = account.valuations.current_anchor.joins(:entry).pick(Arel.sql("entries.updated_at"))
      linked_at.present? && anchor_written_at.present? && anchor_written_at >= linked_at
    end

    # Only candidates that actually match the expectation count: the closest of
    # several far-off amounts is no evidence for any of them.
    def matching_balances(candidates, expected)
      candidates.select { |balance| (signed_balance_amount(balance) - expected).abs <= BALANCE_TIEBREAK_TOLERANCE }
    end

    # Same dates as the entries get (EnableBankingEntry::Processor#date); nil
    # when the row has no usable date.
    def raw_transaction_date(tx)
      return nil if tx.values_at(:booking_date, :value_date, :transaction_date).all?(&:blank?)

      EnableBankingEntry::Processor.transaction_date(tx, enable_banking_item.family.timezone)
    rescue ArgumentError, TypeError
      nil
    end

    def booked_raw_transactions(enable_banking_account)
      enable_banking_account.raw_transactions_payload.to_a.map(&:with_indifferent_access).select do |tx|
        tx[:status] != "PDNG" && !tx[:_pending] && !tx.dig(:extra, :enable_banking, :pending) &&
          !EnableBankingEntry::Processor.unidentified_hold?(tx)
      end
    end

    # Same sign convention as EnableBankingEntry::Processor#amount_value:
    # DBIT (outflow) positive, CRDT (inflow) negative.
    def signed_transaction_amount(tx)
      amount = tx.dig(:transaction_amount, :amount) || tx[:amount]
      absolute = BigDecimal(amount.to_s).abs
      tx[:credit_debit_indicator] == "CRDT" ? -absolute : absolute
    rescue ArgumentError, TypeError
      nil
    end

    def signed_balance_amount(balance)
      amount = balance.dig(:balance_amount, :amount) || balance[:amount]
      return nil if amount.blank?

      parsed = BigDecimal(amount.to_s)
      balance[:credit_debit_indicator].to_s.upcase == "DBIT" ? -parsed : parsed
    rescue ArgumentError, TypeError
      nil
    end

    def parse_balance_timestamp(value)
      return nil if value.blank?
      Time.zone.parse(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    # Banks that always report the duplicate would otherwise add the same warning
    # on every sync; log again only when the candidates or the outcome change.
    # Amounts, not positions, so a bank reordering the same entries stays quiet.
    def capture_balance_tiebreak_debug_log(enable_banking_account, candidates, chosen, stage)
      amount_key = ->(balance) { signed_balance_amount(balance)&.to_s("F").to_s }
      fingerprint = Digest::SHA256.hexdigest(
        [ stage, amount_key.call(chosen), candidates.map(&amount_key).sort ].to_json
      )
      return if last_balance_tiebreak_fingerprint(enable_banking_account) == fingerprint

      DebugLogEntry.capture(
        category: "provider_sync_warning",
        level: "warn",
        message: "Enable Banking reported the same balance type more than once; resolved by #{stage}",
        source: self.class.name,
        provider_key: "enable_banking",
        family: enable_banking_item.family,
        account_provider: enable_banking_account.account_provider,
        metadata: {
          enable_banking_item_id: enable_banking_item.id,
          enable_banking_account_id: enable_banking_account.id,
          balance_type: chosen[:balance_type],
          stage: stage.to_s,
          fingerprint: fingerprint,
          chosen_index: candidates.index(chosen),
          previous_balance_verified: enable_banking_account.balance_verified?,
          credit_limit: enable_banking_account.credit_limit&.to_s("F"),
          candidates: candidates.map do |balance|
            {
              amount: balance.dig(:balance_amount, :amount) || balance[:amount],
              currency: balance_currency(balance),
              credit_debit_indicator: balance[:credit_debit_indicator],
              last_change_date_time: balance[:last_change_date_time],
              reference_date: balance[:reference_date],
              last_committed_transaction: balance[:last_committed_transaction].present?
            }
          end
        }
      )
    end

    def last_balance_tiebreak_fingerprint(enable_banking_account)
      account_provider = enable_banking_account.account_provider
      return nil unless account_provider

      DebugLogEntry
        .where(account_provider: account_provider, category: "provider_sync_warning", source: self.class.name)
        .order(created_at: :desc, id: :desc)
        .first&.metadata&.dig("fingerprint")
    end

    # Guards the CLBD/OPBD/PRCD priority (see BALANCE_TYPE_PRIORITY) against picking a
    # stale period-boundary snapshot when the same response also carries a balance
    # with a strictly newer `reference_date` — an optional Enable Banking field, so
    # absence on either side just skips the check rather than treating it as older.
    def fresher_balance(period_boundary_balance, balances, credit_card_debt: false)
      reference_date = parse_reference_date(period_boundary_balance[:reference_date])
      return nil unless reference_date

      types = freshness_types(normalize_balance_type(period_boundary_balance[:balance_type]), credit_card_debt)

      balances
        .select { |balance| types.include?(normalize_balance_type(balance[:balance_type])) }
        .filter_map { |balance| [ balance, balance_freshness_date(balance) ] }
        .select { |_, date| date && date > reference_date }
        .max_by { |balance, date| [ date, -types.index(normalize_balance_type(balance[:balance_type])) ] }
        &.first
    end

    def freshness_types(period_boundary_type, credit_card_debt)
      types = %w[clbd closingbooked].include?(period_boundary_type) ? CLOSING_BOOKED_FRESHNESS_TYPES : FRESHNESS_BALANCE_TYPES
      credit_card_debt ? types - AVAILABLE_FRESHNESS_TYPES : types
    end

    # Some ASPSPs (Commerzbank DE) date interim balances only by last_change_date_time.
    def balance_freshness_date(balance)
      parse_reference_date(balance[:reference_date]) || parse_reference_date(balance[:last_change_date_time])
    end

    def parse_reference_date(value)
      return nil if value.blank?
      Date.parse(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def normalize_balance_type(type)
      type.to_s.delete("_-").downcase
    end

    def mark_balance_unavailable(enable_banking_account)
      unless enable_banking_account.persisted?
        enable_banking_account.current_balance = nil
        return
      end

      enable_banking_account.update_columns(
        current_balance: nil,
        updated_at: Time.current
      )
    end

    def capture_balance_sync_error(enable_banking_account, error)
      metadata = {
        enable_banking_item_id: enable_banking_item.id,
        enable_banking_account_id: enable_banking_account.id,
        uid: enable_banking_account.uid,
        api_account_id: enable_banking_account.api_account_id,
        previous_current_balance: enable_banking_account.current_balance,
        error_class: error.class.name,
        error_message: sanitized_error_message(error)
      }

      if error.is_a?(Provider::EnableBanking::EnableBankingError)
        metadata[:error_type] = error.error_type.to_s
        metadata[:provider_error] = sanitized_provider_error(error)
      end

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Failed to fetch Enable Banking balance; keeping previous balance and continuing transaction sync",
        source: self.class.name,
        provider_key: "enable_banking",
        family: enable_banking_item.family,
        account_provider: enable_banking_account.account_provider,
        metadata: metadata
      )
    end

    # Surfaces a pagination truncation as a support-visible diagnostic (rather than
    # only a Rails log line) so the /settings/debug UI shows when a sync silently
    # dropped pages beyond a validation error, in case the account ever has more
    # transactions in the requested window than the ASPSP's broken pagination can
    # actually deliver (currently harmless for narrow incremental sync windows, but
    # a wider historical resync could otherwise lose data without any visible sign).
    def capture_pagination_truncation_debug_log(enable_banking_account, transaction_status:, pages_kept:, transactions_kept:, error:)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Enable Banking transaction pagination truncated by a validation error mid-fetch; kept partial results instead of failing the sync",
        source: self.class.name,
        provider_key: "enable_banking",
        family: enable_banking_item.family,
        account_provider: enable_banking_account.account_provider,
        metadata: {
          enable_banking_item_id: enable_banking_item.id,
          enable_banking_account_id: enable_banking_account.id,
          uid: enable_banking_account.uid,
          transaction_status: transaction_status,
          pages_kept: pages_kept,
          transactions_kept: transactions_kept,
          error_type: error.error_type.to_s,
          provider_error: sanitized_provider_error(error)
        }
      )
    end

    # A strategy=longest fetch that stops at the page cap or on a repeated
    # continuation key keeps its rows and is not retried, so the missing
    # history is surfaced here.
    def capture_longest_truncation_debug_log(enable_banking_account, transactions_kept:, reason:)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Enable Banking strategy=longest transaction fetch stopped early; kept partial history",
        source: self.class.name,
        provider_key: "enable_banking",
        family: enable_banking_item.family,
        account_provider: enable_banking_account.account_provider,
        metadata: {
          enable_banking_item_id: enable_banking_item.id,
          enable_banking_account_id: enable_banking_account.id,
          uid: enable_banking_account.uid,
          transactions_kept: transactions_kept,
          reason: reason
        }
      )
    end

    # Surfaces "ASPSP doesn't support PDNG" as a support-visible diagnostic, same
    # rationale as capture_pagination_truncation_debug_log: this is a partial
    # degradation (booked transactions still sync, pending transactions are
    # silently skipped) that was previously only visible via Rails.logger.
    def capture_pdng_unsupported_debug_log(enable_banking_account, error:)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "ASPSP does not support the PDNG transaction status; skipping pending transactions and continuing with booked transactions only",
        source: self.class.name,
        provider_key: "enable_banking",
        family: enable_banking_item.family,
        account_provider: enable_banking_account.account_provider,
        metadata: {
          enable_banking_item_id: enable_banking_item.id,
          enable_banking_account_id: enable_banking_account.id,
          uid: enable_banking_account.uid,
          error_type: error.error_type.to_s,
          provider_error: sanitized_provider_error(error)
        }
      )
    end

    def sanitized_error_message(error)
      return error.message unless error.is_a?(Provider::EnableBanking::EnableBankingError)

      provider_error = sanitized_provider_error(error)
      provider_error[:message].presence ||
        provider_error[:error].presence ||
        provider_error[:error_type].presence ||
        error.error_type.to_s
    end

    def sanitized_provider_error(error)
      response_data = error.response_data
      response_data = response_data.with_indifferent_access if response_data.respond_to?(:with_indifferent_access)

      metadata = { error_type: error.error_type.to_s }
      return metadata unless response_data.is_a?(Hash)

      metadata[:code] = response_data[:code] if response_data[:code].present?
      metadata[:error] = response_data[:error] if response_data[:error].present?
      metadata[:message] = response_data[:message] if response_data[:message].present?

      detail = response_data[:detail]
      detail = detail.with_indifferent_access if detail.respond_to?(:with_indifferent_access)

      if detail.is_a?(Hash)
        metadata[:detail_message] = detail[:message] if detail[:message].present?
        metadata[:detail_error_name] = detail[:error_name] if detail[:error_name].present?
      end

      metadata
    end

    def promote_session_invalid(existing, new)
      return new if existing.nil?
      return new if new == I18n.t("enable_banking_items.errors.session_invalid")
      existing
    end

    def include_pending?
      Setting.syncs_include_pending
    end

    def fetch_and_store_transactions(enable_banking_account)
      first_fetch = first_transactions_fetch?(enable_banking_account)
      start_date = determine_sync_start_date(enable_banking_account)
      include_pending = include_pending?

      # Record before the earliest fetch that can contribute pending rows.
      # BOOK responses can include pending/hold rows that are tagged below.
      pending_observation_at_by_account[enable_banking_account.id] ||= Time.current if include_pending

      all_transactions, book_truncated = fetch_paginated_transactions(
        enable_banking_account,
        start_date: start_date,
        transaction_status: "BOOK",
        psu_headers: enable_banking_item.build_psu_headers,
        strategy: first_fetch ? "longest" : nil
      )
      truncated = first_fetch && book_truncated
      if truncated
        Rails.logger.warn "EnableBankingItem::Importer - strategy=longest fetch for account #{enable_banking_account.uid} was cut short; the stored history may be incomplete"
        pending_set_incomplete << enable_banking_account.id if include_pending
      end

      if include_pending
        # Tag any transaction in all_transactions (fetched as BOOK but actually PDNG or an unidentified hold) with _pending: true
        all_transactions = all_transactions.map do |tx|
          tx_ia = tx.with_indifferent_access
          is_pending = tx_ia[:status] == "PDNG" || EnableBankingEntry::Processor.unidentified_hold?(tx_ia)
          is_pending ? tx_ia.merge(_pending: true) : tx_ia
        end
      else
        # If include_pending is false, we must filter out any pending transactions
        # that were returned (e.g. if the bank ignores transaction_status="BOOK" or returns unfinalized holds).
        all_transactions = all_transactions.reject do |tx|
          tx_ia = tx.with_indifferent_access
          tx_ia[:status] == "PDNG" || EnableBankingEntry::Processor.unidentified_hold?(tx_ia)
        end
      end

      pending_transactions = []
      if include_pending
        # Also fetch pending transactions (visible for 1-3 days before they become BOOK) if setting is enabled.
        # The BOOK fetch above used the same date_from/date_to and succeeded, so any 422 raised here is
        # necessarily about the transaction_status param. Different ASPSPs reject it with different bodies
        # (e.g. ImaginV2 returns WRONG_REQUEST_PARAMETERS; others mention "transactionStatus" verbatim),
        # so we treat every validation_error on PDNG as "ASPSP doesn't support pending" and continue with
        # the booked transactions only. (Issue #1805)
        # Trade Republic rejects the same request with a 400 (:bad_request) instead of a
        # 422 (:validation_error), so both error types are treated as "PDNG unsupported". (Issue #392)
        begin
          # Pending rows are only a few days old, so a first fetch without a
          # start date still sends a short, explicit window here. Recorded so a
          # balance fetched later can prove the holds are from the same
          # observation (see pending_observation_consistent?).
          pending_observation_at_by_account[enable_banking_account.id] ||= Time.current
          # The window is never bounded by the incremental sync cutoff: a hold
          # made yesterday is still active today, and leaving it out would
          # understate the pending total the balance is adjusted by and the
          # holds a credit limit is inferred from.
          pending_start_date = pending_sync_start_date(start_date)
          pending_transactions, pending_truncated, pending_effective_start_date = fetch_paginated_transactions(
            enable_banking_account,
            start_date: pending_start_date,
            transaction_status: "PDNG",
            psu_headers: enable_banking_item.build_psu_headers
          )
          shortened_pending_coverage = pending_effective_start_date.present? &&
            pending_effective_start_date.to_date > pending_start_date
          if pending_truncated || shortened_pending_coverage
            pending_set_incomplete << enable_banking_account.id
            reason = pending_truncated ? "was truncated" : "started at #{pending_effective_start_date}"
            Rails.logger.warn "EnableBankingItem::Importer - PDNG transaction fetch for account #{enable_banking_account.uid} #{reason}; the pending set may be incomplete"
          end
        rescue Provider::EnableBanking::EnableBankingError => e
          raise unless [ :validation_error, :bad_request ].include?(e.error_type)
          # The pending set is unknown, so the balance's pending total is too
          # (see fetch_and_update_balance).
          pending_set_incomplete << enable_banking_account.id
          api_error = e.response_data.is_a?(Hash) ? (e.response_data[:error] || e.response_data["error"]) : nil
          Rails.logger.warn "EnableBankingItem::Importer - ASPSP does not support PDNG transaction status for account #{enable_banking_account.uid}, skipping pending transactions. API error: #{api_error || e.message}"
          capture_pdng_unsupported_debug_log(enable_banking_account, error: e)
        end
      end

      booked_transactions = all_transactions.reject { |tx| tx.with_indifferent_access[:_pending] }

      book_fingerprints = booked_transactions
        .map { |tx| EnableBankingEntry::Processor.compute_external_id(tx) }
        .compact.to_set

      # Also index all booked entry_references so a pending row that lacks
      # transaction_id can still be matched when the settled BOOK row adds one
      # (fingerprints differ; entry_reference stays the same across settlement).
      book_entry_refs = booked_transactions
        .map { |tx| tx.with_indifferent_access[:entry_reference].presence }
        .compact.to_set

      pending_transactions.reject! do |tx|
        tx_ia = tx.with_indifferent_access
        fp = EnableBankingEntry::Processor.compute_external_id(tx_ia)
        entry_ref = tx_ia[:entry_reference].presence
        (fp.present? && book_fingerprints.include?(fp)) ||
          (entry_ref.present? && book_entry_refs.include?(entry_ref))
      end

      all_transactions = all_transactions + tag_as_pending(pending_transactions)

      # Deduplicate API response: Enable Banking sometimes returns the same logical
      # transaction with different entry_reference IDs in the same response.
      # Remove content-level duplicates before storing. (Issue #954)
      #
      # A pending row removed here may have been a second real hold collapsed
      # into the row that survives, so the credit-limit inference (which sums
      # the surviving holds) must abstain for this account. Stored-transaction
      # deduplication is unchanged.
      pending_before_dedup = all_transactions.count { |tx| EnableBankingEntry::Processor.pending_payload?(tx) }
      all_transactions = deduplicate_api_transactions(all_transactions)
      if all_transactions.count { |tx| EnableBankingEntry::Processor.pending_payload?(tx) } < pending_before_dedup
        pending_dedup_collapsed << enable_banking_account.id
      end

      # The pending rows the bank reports right now, which pending_balance_adjustment
      # adds back to a pending-inclusive balance. Taken before the date filter:
      # the bank's balance counts every one of them. Rows are tagged _pending
      # only when pending sync is on. A pending row from the booked response
      # whose booked row came back too has settled, as for the PDNG rows above.
      # Recorded below, once the transactions are stored.
      pending_rows =
        all_transactions.map(&:with_indifferent_access).select do |tx|
          next false unless tx[:_pending]

          fp = EnableBankingEntry::Processor.compute_external_id(tx)
          entry_ref = tx[:entry_reference].presence
          !((fp.present? && book_fingerprints.include?(fp)) || (entry_ref.present? && book_entry_refs.include?(entry_ref)))
        end

      # Post-fetch safety filter: some ASPSPs ignore date_from or return extra transactions
      all_transactions = filter_transactions_by_date(all_transactions, start_date)

      transactions_count = all_transactions.count

      stored_payload = enable_banking_account.raw_transactions_payload.as_json
      # A copy: pruning the stored array in place would leave the record dirty,
      # and the guarded write below cannot lock a record with unsaved changes.
      existing_transactions = enable_banking_account.raw_transactions_payload.to_a.dup

      removed_pending = false

      unless include_pending
        removed_pending = existing_transactions.reject! { |tx| pending_row?(tx) }
      end

      if all_transactions.any?

        # C4: Remove stored PDNG entries that have now settled as BOOK.
        # Two match strategies run in parallel:
        # 1. Fingerprint: covers same-ID rows and ID-less rows matched by content.
        # 2. Entry-reference cross-match: covers the case where a pending row had
        #    no transaction_id but the settled BOOK row gained one — fingerprints
        #    diverge (enable_banking_<ref> vs enable_banking_<txn_id>) but the
        #    shared entry_reference is a reliable settlement signal.
        booked_transactions_for_settlement = all_transactions.reject { |tx| tx.with_indifferent_access[:_pending] }

        book_fingerprints = booked_transactions_for_settlement
          .map { |tx| EnableBankingEntry::Processor.compute_external_id(tx) }
          .compact.to_set

        book_entry_refs = booked_transactions_for_settlement
          .map { |tx| tx.with_indifferent_access[:entry_reference].presence }
          .compact.to_set

        if include_pending
          removed_pending ||= existing_transactions.reject! do |tx|
            tx = tx.with_indifferent_access
            next false unless pending_row?(tx)

            fp = EnableBankingEntry::Processor.compute_external_id(tx)
            entry_ref = tx[:entry_reference].presence
            (fp.present? && book_fingerprints.include?(fp)) ||
              (entry_ref.present? && book_entry_refs.include?(entry_ref))
          end
        end

        # Only a fetched row describing the same movement, or carrying the same id
        # (the ASPSP corrected its amount, remittance or counterparty), supersedes
        # a stored one. A row the response left out may lie outside the window the
        # ASPSP served, or on a page that was never fetched.
        ids_by_row = external_ids_by_row(existing_transactions + all_transactions)
        superseded_rows = content_pairs(existing_transactions, all_transactions, ids_by_row, ids_by_row).map(&:first)
        superseded_set = Set.new.compare_by_identity.merge(superseded_rows)
        stored_by_id = existing_transactions.group_by { |row| ids_by_row[row] }
        fetched_by_id = all_transactions.group_by { |row| ids_by_row[row] }
        existing_transactions.each do |row|
          id = ids_by_row[row]
          next if id.blank? || superseded_set.include?(row)
          next unless stored_by_id[id].one? && fetched_by_id[id]&.one?
          next unless redelivered_correction?(row, fetched_by_id[id].first)

          superseded_rows << row
          superseded_set << row
        end
        retained_transactions = existing_transactions.reject { |tx| superseded_set.include?(tx) }

        next_snapshot, incoming_transactions = merge_transaction_rows(
          existing_transactions, retained_transactions, all_transactions, ids_by_row
        )

        if removed_pending || next_snapshot.as_json != existing_transactions.as_json
          # The re-keys and the snapshot they describe commit or roll back together.
          write_snapshot_unless_changed(enable_banking_account, stored_payload) do
            rekey_rotated_identifiers!(
              enable_banking_account, existing_transactions, next_snapshot, superseded_rows, incoming_transactions
            )

            enable_banking_account.upsert_enable_banking_transactions_snapshot!(next_snapshot)
          end
        end
      elsif removed_pending
        write_snapshot_unless_changed(enable_banking_account, stored_payload) do
          enable_banking_account.upsert_enable_banking_transactions_snapshot!(existing_transactions)
        end
      end

      # A completed first fetch always leaves a payload, even an empty one, so
      # the next fetch is incremental (nil means "never fetched").
      if enable_banking_account.raw_transactions_payload.nil?
        write_snapshot_unless_changed(enable_banking_account, stored_payload) do
          enable_banking_account.upsert_enable_banking_transactions_snapshot!([])
        end
      end

      # Only now: a fetch or snapshot write that raised leaves no rows for the
      # account, so its balance is withheld (see pending_adjustment_unknown?).
      pending_rows_by_account[enable_banking_account.id] = pending_rows

      { success: true, transactions_count: transactions_count, truncated: truncated }
    rescue Provider::EnableBanking::EnableBankingError => e
      Rails.logger.error "EnableBankingItem::Importer - Error fetching transactions for account #{enable_banking_account.uid}: #{e.message}"
      { success: false, transactions_count: 0, error: handle_sync_error(e), exception: e }
    rescue => e
      Rails.logger.error "EnableBankingItem::Importer - Unexpected error fetching transactions for account #{enable_banking_account.uid}: #{e.class} - #{e.message}"
      { success: false, transactions_count: 0, error: handle_sync_error(e), exception: e }
    end

    # Collapse rows the API returns more than once for the same movement.
    #
    # Two real same-day payments, with no transaction_id or a shared one (it is
    # not guaranteed unique), can match on every content field and differ only
    # in entry_reference, which Enable Banking documents as the per-account
    # identifier of a booked entry. Booked rows with distinct references
    # therefore stay apart, while pending and reference-less copies of the same
    # content still collapse into them.
    def deduplicate_api_transactions(transactions)
      reference_groups = transactions.each_with_object(Set.new) do |tx, groups|
        tx = tx.with_indifferent_access
        groups.add(build_transaction_content_key(tx)) if distinct_booked_reference?(tx)
      end

      seen = {}
      duplicates_removed = 0

      result = transactions.select do |tx|
        tx = tx.with_indifferent_access
        key = build_transaction_content_key(tx)

        if reference_groups.include?(key)
          # Prefer booked rows over their otherwise identical pending/ID-less
          # copies, regardless of which appears first in the response.
          unless distinct_booked_reference?(tx)
            duplicates_removed += 1
            next false
          end
          key = [ key, tx[:entry_reference] ]
        end

        if seen[key]
          duplicates_removed += 1
          false
        else
          seen[key] = true
          true
        end
      end

      if duplicates_removed > 0
        Rails.logger.info(
          "EnableBankingItem::Importer - Removed #{duplicates_removed} content-level " \
          "duplicate(s) from API response (#{transactions.count} → #{result.count} transactions)"
        )
      end

      result
    end

    def distinct_booked_reference?(tx)
      tx[:entry_reference].present? && !EnableBankingEntry::Processor.pending_payload?(tx)
    end

    # Build the content key for deduplication. Different entry_reference values
    # can share it; deduplicate_api_transactions decides whether they stay apart.
    # transaction_id is included as one component — not a standalone key —
    # because the Enable Banking API docs state it is not guaranteed to be
    # unique. credit_debit_indicator (CRDT/DBIT) is included because
    # transaction_amount.amount is always positive — without it, a payment
    # and a same-day refund of the same amount would produce identical keys.
    # status (BOOK/PDNG) is intentionally excluded: the same logical transaction
    # may appear as PDNG then BOOK across imports and must not create duplicates.
    # Identical real operations share this key; their booked references tell
    # them apart (EnableBankingEntry::Processor.external_ids_for gives rows
    # sharing a transaction_id their own ids).
    def build_transaction_content_key(tx)
      date = tx[:booking_date].presence || tx[:value_date].presence || tx[:transaction_date]
      amount = tx.dig(:transaction_amount, :amount).presence || tx[:amount]
      currency = tx.dig(:transaction_amount, :currency).presence || tx[:currency]
      creditor = tx.dig(:creditor, :name).presence || tx[:creditor_name]
      debtor = tx.dig(:debtor, :name).presence || tx[:debtor_name]
      remittance = tx[:remittance_information]
      remittance_key = remittance.is_a?(Array) ? remittance.compact.map(&:to_s).sort.join("|") : remittance.to_s
      tid = tx[:transaction_id]
      direction = tx[:credit_debit_indicator]

      [ date, amount, currency, creditor, debtor, remittance_key, tid, direction ].map(&:to_s).join("\x1F")
    end

    class PaginationTruncatedError < StandardError; end

    # Returns the rows fetched and whether the fetch stopped before the last
    # page (page cap, repeated continuation key, or a 400/422 on a later page).
    # A partial result also leaves the account's pending set incomplete.
    def fetch_paginated_transactions(enable_banking_account, start_date:, transaction_status:, psu_headers: {}, strategy: nil)
      all_transactions = []
      truncated = false
      continuation_key = nil
      previous_continuation_key = nil
      effective_start_date = nil
      page_count = 0
      max_pages = strategy.present? ? MAX_LONGEST_PAGINATION_PAGES : MAX_PAGINATION_PAGES

      loop do
        page_count += 1

        if page_count > max_pages
          msg = "EnableBankingItem::Importer - Pagination limit exceeded for account #{enable_banking_account.uid} (status=#{transaction_status}). Stopped after #{max_pages} pages."
          raise PaginationTruncatedError, msg
        end

        begin
          transactions_data = enable_banking_provider.get_account_transactions(
            account_id: enable_banking_account.api_account_id,
            date_from: start_date,
            continuation_key: continuation_key,
            transaction_status: transaction_status,
            psu_headers: psu_headers,
            strategy: strategy
          )
        rescue Provider::EnableBanking::EnableBankingError => e
          # Some ASPSPs (e.g. Trade Republic via Enable Banking) issue a continuation_key
          # that their own API then rejects on the next page as mismatched with
          # transaction_status (422 WRONG_REQUEST_PARAMETERS: "transactionStatus in
          # request is not the same as in continuationKey", surfaced as :validation_error;
          # Trade Republic's PDNG fetch specifically surfaces the same underlying issue as
          # a plain 400/:bad_request instead). Failing outright would discard every page
          # already fetched, so once at least one page has succeeded, treat either error
          # type as "pagination exhausted" and keep the partial result — symmetric with the
          # PDNG-unsupported handling below, which already tolerates both types for the same
          # reason. A validation error on the very first page has no prior data to fall back
          # on and is a real failure, so it still propagates.
          # WRONG_TRANSACTIONS_PERIOD is excluded even mid-pagination: it means the
          # date range itself is invalid (already retried once with a corrected
          # date_from in Provider::EnableBanking#get_account_transactions), not that
          # pagination is exhausted, so swallowing it here would silently drop the
          # remaining pages instead of surfacing a retryable failure. (Issue #392)
          raise if ![ :validation_error, :bad_request ].include?(e.error_type) || page_count == 1 || e.wrong_transactions_period?
          # error (not warn): this discards data for any ASPSP/scenario matching this
          # error_type mid-pagination, not just the specific Trade Republic continuationKey
          # mismatch this was written for — worth surfacing prominently in case a future
          # ASPSP hits this path for a genuinely different reason.
          Rails.logger.error "EnableBankingItem::Importer - Validation error mid-pagination for account #{enable_banking_account.uid} (status=#{transaction_status}), keeping #{all_transactions.count} transaction(s) from #{page_count - 1} page(s). #{e.message}"
          capture_pagination_truncation_debug_log(
            enable_banking_account,
            transaction_status: transaction_status,
            pages_kept: page_count - 1,
            transactions_kept: all_transactions.count,
            error: e
          )
          pending_set_incomplete << enable_banking_account.id
          truncated = true
          break
        end

        transactions = transactions_data[:transactions] || []
        effective_start_date ||= transactions_data[:effective_date_from] || start_date
        all_transactions.concat(transactions)

        previous_continuation_key = continuation_key
        continuation_key = transactions_data[:continuation_key]

        if continuation_key.present? && continuation_key == previous_continuation_key
          msg = "EnableBankingItem::Importer - Repeated continuation_key detected for account #{enable_banking_account.uid} (status=#{transaction_status}). Breaking after #{page_count} pages."
          raise PaginationTruncatedError, msg
        end

        break if continuation_key.blank?
      end

      [ all_transactions, truncated, effective_start_date || start_date ]
    rescue PaginationTruncatedError => e
      # Log as warning and return collected partial data instead of failing entirely.
      # This ensures accounts with huge history don't lose all synced data.
      Rails.logger.warn(e.message)
      pending_set_incomplete << enable_banking_account.id
      if strategy.present?
        capture_longest_truncation_debug_log(enable_banking_account, transactions_kept: all_transactions.count, reason: e.message)
      end
      [ all_transactions, true, effective_start_date || start_date ]
    end

    # Accounts whose pending rows this sync may not all have seen: the ASPSP
    # rejected the PDNG request, or a transaction fetch kept a partial result.
    def pending_set_incomplete
      @pending_set_incomplete ||= Set.new
    end

    # Accounts whose pending rows content deduplication collapsed this sync:
    # a removed pending row may have been a second real hold rather than a
    # redelivery of the row that survived.
    def pending_dedup_collapsed
      @pending_dedup_collapsed ||= Set.new
    end

    # Ids are resolved over stored and fetched rows together so rows sharing a
    # transaction_id can still be told apart by entry_reference.
    def external_ids_by_row(rows)
      rows.zip(EnableBankingEntry::Processor.external_ids_for(rows)).to_h
    end

    # A fetched row sharing a stored row's id is a corrected redelivery only when
    # nothing marks it as another movement. A pending row never replaces a booked
    # one. Rows without an entry_reference can share an id through a reused
    # transaction_id alone, so they must also share a date.
    def redelivered_correction?(stored_row, fetched_row)
      return false if pending_row?(fetched_row) && !pending_row?(stored_row)

      stored_reference = stored_row.with_indifferent_access[:entry_reference].to_s
      fetched_reference = fetched_row.with_indifferent_access[:entry_reference].to_s
      return stored_reference == fetched_reference if stored_reference.present? || fetched_reference.present?

      stored_date = row_date(stored_row)
      stored_date.present? && stored_date == row_date(fetched_row)
    end

    def merge_transaction_rows(existing_transactions, retained_transactions, fetched_transactions, ids_by_row)
      retained_ids = retained_transactions.map { |row| ids_by_row[row] }.compact.to_set
      incoming_transactions = fetched_transactions.select do |row|
        id = ids_by_row[row]
        id.present? && !retained_ids.include?(id)
      end

      stored_positions = existing_transactions.map { |row| ids_by_row[row] }.each_with_index.to_h
      snapshot = (retained_transactions + incoming_transactions).sort_by.with_index do |row, index|
        [ stored_positions.fetch(ids_by_row[row], existing_transactions.size), index ]
      end
      [ snapshot, incoming_transactions ]
    end

    def filter_transactions_by_date(transactions, start_date)
      return transactions unless start_date

      transactions.reject do |tx|
        date = row_date(tx)
        date.present? && date < start_date
      end
    end

    # Pairs stored rows with fetched rows describing the same movement. A row that
    # kept its id pairs with itself first, so a reordered response cannot hand one
    # movement's id to another; the rest pair by position, keeping multiplicity.
    def content_pairs(stored_rows, fetched_rows, stored_ids, fetched_ids)
      fetched_by_content = fetched_rows.group_by { |row| content_key(row) }

      stored_rows.group_by { |row| content_key(row) }.flat_map do |key, old_rows|
        new_rows = key && fetched_by_content[key]
        next [] unless new_rows

        unpaired_new = new_rows.dup
        unchanged = []
        rotated = []
        old_rows.each do |old_row|
          old_id = stored_ids[old_row]
          index = old_id.present? && unpaired_new.index { |row| fetched_ids[row] == old_id }
          index ? unchanged << [ old_row, unpaired_new.delete_at(index) ] : rotated << old_row
        end

        unchanged + rotated.zip(unpaired_new).select { |_old_row, new_row| new_row }
      end
    end

    def content_key(transaction)
      content_id = EnableBankingEntry::Processor.compute_external_id(
        transaction.with_indifferent_access.except(:transaction_id, :entry_reference)
      )
      [ pending_row?(transaction), content_id ] if content_id.present?
    end

    # Points existing entries at the ids the ASPSP now uses for the same
    # movements, so the processor updates them (keeping category, merchant,
    # notes and transfer links) instead of inserting beside them.
    def rekey_rotated_identifiers!(enable_banking_account, existing_transactions, next_snapshot, superseded_rows, fetched_rows)
      account = enable_banking_account.current_account
      return if account.blank? || superseded_rows.empty?

      processor = EnableBankingEntry::Processor
      old_ids = existing_transactions.zip(processor.external_ids_for(existing_transactions, account: account)).to_h
      new_ids = next_snapshot.zip(processor.external_ids_for(next_snapshot, account: account)).to_h

      renames = content_pairs(superseded_rows, fetched_rows, old_ids, new_ids).filter_map do |old_row, new_row|
        old_id = old_ids[old_row]
        new_id = new_ids[new_row]
        [ old_id, new_id, new_row ] if old_id.present? && new_id.present? && old_id != new_id
      end
      return if renames.empty?

      entries = account.entries.where(source: "enable_banking")
      taken_ids = entries.where(external_id: renames.map(&:second)).pluck(:external_id).to_set
      entries_by_old_id = entries.where(external_id: renames.map(&:first)).includes(:entryable).lock.index_by(&:external_id)

      renames.each do |old_id, new_id, new_row|
        next if taken_ids.include?(new_id)

        entry = entries_by_old_id[old_id]
        next unless entry && entry.external_id == old_id

        entry.update_column(:external_id, new_id)
        taken_ids << new_id
        if !pending_row?(new_row) && entry.entryable.is_a?(Transaction)
          new_reference = new_row.with_indifferent_access[:entry_reference].to_s.presence
          entry.entryable.update_column(:provider_entry_reference, new_reference)
        end
      end
    end

    # Skips the write when another sync replaced the snapshot after this one read
    # it; re-keying against a stale snapshot would insert a duplicate entry.
    def write_snapshot_unless_changed(enable_banking_account, stored_payload)
      ActiveRecord::Base.transaction do
        enable_banking_account.lock!
        if enable_banking_account.raw_transactions_payload.as_json == stored_payload
          yield
        else
          Rails.logger.info "EnableBankingItem::Importer - snapshot for account #{enable_banking_account.uid} changed during sync, skipping write"
        end
      end
    end

    # Dated as EnableBankingEntry::Processor dates the entry, in the family's zone.
    def row_date(transaction)
      tx = transaction.with_indifferent_access
      return nil if (tx[:booking_date] || tx[:value_date] || tx[:transaction_date]).blank?

      EnableBankingEntry::Processor.transaction_date(tx, enable_banking_item.family&.timezone)
    rescue ArgumentError, TypeError, RangeError
      nil
    end

    # A row is pending either as stored (extra.enable_banking.pending, written by
    # the processor) or as freshly tagged by tag_as_pending during this fetch.
    def pending_row?(transaction)
      tx = transaction.with_indifferent_access
      pending = tx.dig(:extra, :enable_banking, :pending) || tx[:_pending] || EnableBankingEntry::Processor.unidentified_hold?(tx)
      pending ? true : false
    end

    def tag_as_pending(transactions)
      transactions.map { |tx| tx.merge(_pending: true) }
    end

    def find_enable_banking_account_by_hash(hash_value)
      return nil if hash_value.blank?

      # First: exact uid match (primary identification_hash)
      account = enable_banking_item.enable_banking_accounts.find_by(uid: hash_value.to_s)
      return account if account

      # Second: search in identification_hashes array (PostgreSQL JSONB contains operator)
      enable_banking_item.enable_banking_accounts
        .where("identification_hashes @> ?", [ hash_value.to_s ].to_json)
        .first
    end

    def sync_uids_from_accounts_data(accounts_data)
      return if accounts_data.blank?

      accounts_data.each do |ad|
        next unless ad.is_a?(Hash)
        ad = ad.with_indifferent_access
        identification_hash = ad[:identification_hash]
        current_uid = ad[:uid]
        next if identification_hash.blank? || current_uid.blank?

        eb_acc = find_enable_banking_account_by_hash(identification_hash)
        next unless eb_acc
        # Update the API account_id (UUID) if it has changed (UIDs are session-scoped)
        eb_acc.update!(account_id: current_uid) if eb_acc.account_id != current_uid
      end
    end

    # nil means this account's transactions were never fetched. A completed
    # fetch always stores an array, even an empty one.
    def first_transactions_fetch?(enable_banking_account)
      enable_banking_account.raw_transactions_payload.nil?
    end

    def full_history_fetch?
      @full_history_requested_at.present?
    end

    def handle_full_history_request
      capture_full_history_request
      return unless full_history_fetch?

      fetch_unlinked_accounts_after_authorization
      finish_full_history_request
    end

    def newer_full_history_request?
      requested_at = EnableBankingItem.where(id: enable_banking_item.id).pick(:full_history_fetch_requested_at)
      requested_at.present? && requested_at != @full_history_requested_at
    end

    # Read from the database rather than the in-memory item, which a sync may
    # have loaded before the authorization committed. A request older than
    # FULL_HISTORY_REQUEST_WINDOW is dropped.
    def capture_full_history_request
      @full_history_incomplete = false
      requested_at = EnableBankingItem.where(id: enable_banking_item.id).pick(:full_history_fetch_requested_at)

      if requested_at && requested_at < FULL_HISTORY_REQUEST_WINDOW.ago
        Rails.logger.warn "EnableBankingItem::Importer - Dropping the full-history request from #{requested_at.iso8601} for item #{enable_banking_item.id}: older than #{FULL_HISTORY_REQUEST_WINDOW.inspect}"
        clear_full_history_request(requested_at)
        requested_at = nil
      end

      @full_history_requested_at = requested_at
    end

    # The request stays for the next sync unless every early fetch in this one
    # succeeded. Clearing compares against the value read at the start of this
    # sync, so an authorization that lands while it runs keeps its own request.
    def finish_full_history_request
      clear_full_history_request(@full_history_requested_at) unless @full_history_incomplete
    end

    def clear_full_history_request(requested_at)
      EnableBankingItem.where(id: enable_banking_item.id, full_history_fetch_requested_at: requested_at)
                       .update_all(full_history_fetch_requested_at: nil)
    end

    def unlinked_accounts
      enable_banking_item.enable_banking_accounts
                         .left_joins(:account_provider)
                         .where(account_providers: { id: nil })
    end

    # Right after an authorization, also fetch the accounts that are not linked
    # yet and have never been fetched, so their first (longest) fetch happens
    # inside the bank's full-history window (Revolut: 5 minutes after SCA)
    # instead of after the setup modal is submitted. The rows stay raw until
    # the account is linked. An account with stored rows is left alone: some
    # banks issue new transaction identifiers in every session, so a second
    # longest fetch could import its history twice. Failures are retried while
    # the request is fresh, never fail the sync, and are captured as debug log
    # entries. Accounts the user ignored are not fetched.
    def fetch_unlinked_accounts_after_authorization
      enable_banking_item.enable_banking_accounts.needs_setup.where(raw_transactions_payload: nil).each do |enable_banking_account|
        # Makes the rows purgeable while the account stays unlinked (see
        # purge_stale_unlinked_transactions). Set before the fetch, so stored
        # rows are never left without it.
        enable_banking_account.update_columns(early_fetched_at: Time.current)
        result = fetch_and_store_transactions(enable_banking_account)
        if result[:success]
          @early_fetch_truncated += 1 if result[:truncated]
        else
          @full_history_incomplete = true
          capture_early_fetch_failure(enable_banking_account, result[:exception])
        end
      rescue => e
        @full_history_incomplete = true
        Rails.logger.warn "EnableBankingItem::Importer - Early transaction fetch failed for unlinked account #{enable_banking_account.uid}: #{e.message}"
        capture_early_fetch_failure(enable_banking_account, e)
      end
    end

    # Only the provider's own error fields are stored. Other errors keep just
    # their class, since their message can carry a response body.
    def capture_early_fetch_failure(enable_banking_account, error)
      metadata = {
        enable_banking_item_id: enable_banking_item.id,
        enable_banking_account_id: enable_banking_account.id,
        uid: enable_banking_account.uid,
        full_history_requested_at: @full_history_requested_at&.iso8601,
        error_class: error&.class&.name
      }
      metadata[:provider_error] = sanitized_provider_error(error) if error.is_a?(Provider::EnableBanking::EnableBankingError)

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Enable Banking transaction fetch after authorization failed for an unlinked account; retried while the full-history request is open",
        source: self.class.name,
        provider_key: "enable_banking",
        family: enable_banking_item.family,
        metadata: metadata
      )
    end

    # The start of the window a pending (PDNG) fetch asks for. Active holds can
    # be older than the incremental cutoff — a hold placed yesterday is still
    # pending today — so the pending window is always a fixed recent span
    # instead of the booked fetch's start date. It is never later than the
    # booked window's start, so a first fetch that asks for longer history still
    # asks for at least as much pending history.
    def pending_sync_start_date(booked_start_date)
      window_start = PENDING_LOOKBACK.ago.to_date
      booked_start_date ? [ booked_start_date, window_start ].min : window_start
    end

    def determine_sync_start_date(enable_banking_account)
      if first_transactions_fetch?(enable_banking_account)
        # The first fetch asks for strategy=longest. The user's start date, when
        # set, is the lower bound (never after today); without one the ASPSP
        # returns all it allows.
        [ enable_banking_item.sync_start_date, Date.current ].min if enable_banking_item.sync_start_date
      else
        incremental_sync_start_date(enable_banking_account)
      end
    end

    # 7 days before the older of the last completed sync and the newest stored
    # row. The stored rows cover an account that was not fetched while the item
    # kept syncing (for example linked again after being unlinked, or linked to
    # an existing account), so its incremental fetch doesn't leave a gap. The
    # stored-row term never goes past STORED_ROW_LOOKBACK_LIMIT, overlap
    # included, so a dormant account doesn't ask for more than the ASPSP serves
    # without SCA on every sync. An account with no stored rows has no anchor,
    # so it uses that limit. The last-sync term is not clamped, so a long
    # outage is handled as before. Nothing before the user's start date is
    # requested, and nothing after today.
    def incremental_sync_start_date(enable_banking_account)
      newest_stored = newest_stored_transaction_date(enable_banking_account)
      stored_row_start = [ newest_stored && newest_stored - 7.days, STORED_ROW_LOOKBACK_LIMIT.ago.to_date ].compact.max

      start = [
        enable_banking_item.last_synced_at && (enable_banking_item.last_synced_at.to_date - 7.days),
        stored_row_start
      ].compact.min

      [ [ start, enable_banking_item.sync_start_date ].compact.max, Date.current ].min
    end

    def newest_stored_transaction_date(enable_banking_account)
      newest = enable_banking_account.raw_transactions_payload.to_a.filter_map do |tx|
        tx = tx.with_indifferent_access
        date_str = tx[:booking_date] || tx[:value_date] || tx[:transaction_date]
        Date.parse(date_str.to_s) if date_str.present?
      rescue ArgumentError
        nil
      end.max
    end
end
