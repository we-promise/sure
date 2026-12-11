class SimplefinAccount::Investments::HoldingsProcessor
  def initialize(simplefin_account)
    @simplefin_account = simplefin_account
  end

  # SimplefinHoldingsApplyJob and the sync's own account processing can run
  # this for the same account at the same time, and an import storing a newer
  # payload updates the same simplefin_accounts row. The row lock serialises
  # them: the lock reloads the row, so a run always works from the payload
  # stored when it starts, and an import waits until the run commits.
  def process
    simplefin_account.with_lock { process_holdings }
  end

  def process_holdings
    payload = holdings_data
    if payload.empty?
      # An explicit [] says the account holds nothing; a missing payload
      # says nothing about it.
      close_positions if simplefin_account.raw_holdings_payload == []
      return
    end
    return unless [ "Investment", "Crypto" ].include?(account&.accountable_type)

    # SimpleFIN reports one record per LOT, so a single position can arrive as
    # several records sharing a security -- a 401k that splits employee deferral
    # from employer match is the common case. `holdings` is uniquely indexed on
    # (account_id, security_id, date, currency), so importing lots one at a time
    # makes each overwrite the last and the account silently loses the value of
    # every lot but one. Combine them into the position they represent first.
    positions = {}
    # Records this payload could not read or save. Only a payload read in
    # full can say a position is gone.
    not_imported = []
    # The lots that were not read, as [ticker, currency]: the ticker the
    # symbol resolves as, stripped, in upper case and with a crypto symbol in
    # the CRYPTO: namespace, so a lot differing in case, in surrounding
    # spaces or in that prefix still names its position, and the currency,
    # since the positions are kept per currency. A position
    # is the sum of its lots, so one lot that was not read leaves the
    # position's quantity unknown, and the lots that were read must not be
    # written in its place. A record with no symbol and no description cannot
    # be tied to a position, so it may be a lot of any of them.
    unread_lots = Set.new
    unidentified_records = 0
    snapshot_date = Date.current
    account_provider_id = simplefin_account.account_provider&.id
    # Whether the provider has rows for the day before this run. See
    # carry_unreported_positions_forward.
    first_run_of_day = account_provider_id && !account.holdings.where(account_provider_id: account_provider_id, date: snapshot_date).exists?
    closed_before = account_provider_id && simplefin_account.holdings_closed_on.present?

    payload.each do |simplefin_holding|
      begin
        unless simplefin_holding.is_a?(Hash)
          unidentified_records += 1
          not_imported << { reason: "not_a_record", record: simplefin_holding.class.name }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "not_a_record", record: simplefin_holding.class.name }.to_json)
          next
        end

        holding_id = simplefin_holding["id"]

        # A symbol or description that is neither a string nor a number ties
        # the record to no position, so it may be a lot of any of them.
        malformed = %w[symbol description].select { |key| malformed_identifier?(simplefin_holding[key]) }
        if malformed.any?
          unidentified_records += 1
          not_imported << { reason: "malformed_identifier", fields: malformed, id: holding_id }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "malformed_identifier", fields: malformed, id: holding_id }.to_json)
          next
        end

        # Stripped as Security::Resolver strips it, so the lot keys below and
        # the security name the same ticker.
        symbol = simplefin_holding["symbol"].to_s.strip.presence
        description = simplefin_holding["description"].to_s.strip
        currency = simplefin_holding["currency"].presence || "USD"

        Rails.logger.debug({ event: "simplefin.holding.start", sfa_id: simplefin_account.id, account_id: account&.id, id: holding_id, symbol: symbol, raw: simplefin_holding }.to_json)

        # If symbol is missing but we have a description, create a synthetic ticker
        # This allows tracking holdings like 401k funds that don't have standard symbols
        # Append a hash suffix to ensure uniqueness for similar descriptions
        if symbol.blank? && description.present?
          normalized = description.gsub(/[^a-zA-Z0-9]/, "_").upcase.truncate(24, omission: "")
          hash_suffix = Digest::MD5.hexdigest(description)[0..4].upcase
          symbol = "CUSTOM:#{normalized}_#{hash_suffix}"
          Rails.logger.info("SimpleFin: using synthetic ticker #{symbol} for holding #{holding_id} (#{description})")
        end

        lot = [ security_ticker(symbol, description), currency ]

        unless holding_id.present?
          symbol.present? ? unread_lots << lot : unidentified_records += 1
          not_imported << { reason: "missing_id", symbol: symbol }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "missing_id", id: holding_id, symbol: symbol }.to_json)
          next
        end

        unless symbol.present?
          unidentified_records += 1
          not_imported << { reason: "no_symbol_or_description", id: holding_id }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "no_symbol_or_description", id: holding_id }.to_json)
          next
        end

        # Parse provider data with robust fallbacks across SimpleFin sources
        # NOTE: "value" is intentionally excluded from the market_value fallback chain
        # because some brokerages (e.g. Vanguard, Fidelity) use "value" to mean cost basis,
        # which would cause the system to display average cost as current price. (GH #1182)
        reported_qty = any_of(simplefin_holding, %w[shares quantity qty units])
        reported_market_value = any_of(simplefin_holding, %w[market_value current_value])

        # A record with neither a quantity nor a market value says nothing
        # about the position. Read as zeros, it would pass for an empty
        # position: on its own it would close every position the provider
        # holds, and next to a position it would drop its earlier row for the
        # day. Only a reported zero is evidence of zero.
        if reported_qty.nil? && reported_market_value.nil?
          unread_lots << lot
          not_imported << { reason: "missing_measurements", id: holding_id, symbol: symbol }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "missing_measurements", id: holding_id, symbol: symbol }.to_json)
          next
        end

        qty = parse_decimal(reported_qty)
        market_value = parse_decimal(reported_market_value)
        fallback_price = parse_decimal(any_of(simplefin_holding, %w[purchase_price price unit_price average_cost avg_cost]))

        # A number that is present but unreadable is not a zero. Reading it as
        # one would make the record look like an empty position below, and the
        # purge would drop the position's earlier row for the day. A price only
        # matters when there is no market value to derive it from.
        # An explicit market value of 0 (a delisted or worthless position) is
        # a real value, not a missing one, so it must not fall back to the
        # purchase price. BalanceCalculator already reads it as is. A missing
        # or negative value still falls back.
        has_market_value = !reported_market_value.nil? && !market_value.nil? && !market_value.negative?

        malformed = []
        malformed << "quantity" if qty.nil?
        malformed << "market_value" if market_value.nil?
        malformed << "price" if malformed.empty? && fallback_price.nil? && qty.positive? && !has_market_value
        if malformed.any?
          unread_lots << lot
          not_imported << { reason: "malformed_number", fields: malformed, id: holding_id, symbol: symbol }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "malformed_number", fields: malformed, id: holding_id, symbol: symbol }.to_json)
          next
        end

        # A negative market value is discarded below, as a missing one is.
        # With no quantity beside it the record reports nothing, and read as
        # zeros it would pass for an empty position.
        if reported_qty.nil? && !has_market_value
          unread_lots << lot
          not_imported << { reason: "negative_market_value", id: holding_id, symbol: symbol }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "negative_market_value", id: holding_id, symbol: symbol }.to_json)
          next
        end

        # Resolving can write a security. The savepoint keeps a database error
        # there from aborting the locked transaction the other records need.
        security = SimplefinAccount.transaction(requires_new: true) { resolve_security(symbol, simplefin_holding["description"]) }
        unless security.present?
          unread_lots << lot
          not_imported << { reason: "unresolved_security", id: holding_id, symbol: symbol }
          Rails.logger.debug({ event: "simplefin.holding.skip", reason: "unresolved_security", id: holding_id, symbol: symbol }.to_json)
          next
        end

        raw_cost_basis, cost_basis_source_key = cost_basis_from(simplefin_holding)
        cost_basis = normalize_cost_basis(raw_cost_basis, qty, cost_basis_source_key, institution_reports_total_basis?)

        # Derive price from market_value when present; otherwise fall back to any price field
        price = if has_market_value && qty > 0
          market_value / qty
        else
          fallback_price || 0
        end

        # Compute an amount we can persist (some providers omit market_value)
        computed_amount = if has_market_value
          market_value
        elsif qty > 0 && price > 0
          qty * price
        else
          0
        end

        # SimpleFIN holdings represent a current snapshot, not historical positions.
        # Always use today's date regardless of the `created` timestamp (which is when
        # the holding was first seen by SimpleFIN, not when we observed it).
        holding_date = snapshot_date

        # Skip zero positions with no value to avoid invisible rows. The record
        # was read, so a same-day row it had earlier is still purged.
        next if qty.to_d.zero? && computed_amount.to_d.zero?

        position = positions[[ security.id, currency, holding_date ]] ||= {
          security: security,
          currency: currency,
          date: holding_date,
          qty: 0.to_d,
          amount: 0.to_d,
          # cost_basis is stored PER SHARE, so lots combine into a
          # share-weighted average rather than a sum. That average is only
          # meaningful if EVERY lot reported one -- see basis_complete.
          basis_value: 0.to_d,
          basis_qty: 0.to_d,
          basis_complete: true,
          fallback_price: nil,
          external_ids: [],
          lots: Set.new
        }

        position[:qty] += qty.to_d
        position[:amount] += computed_amount.to_d
        position[:external_ids] << "simplefin_#{holding_id}_#{holding_date}"
        position[:lots] << lot
        position[:fallback_price] ||= price if price.to_d.positive?

        if qty.to_d.positive?
          if cost_basis.present?
            position[:basis_value] += cost_basis.to_d * qty.to_d
            position[:basis_qty] += qty.to_d
          else
            # Averaging over only the lots that reported a basis would apply
            # that figure to shares whose cost is genuinely unknown, inventing
            # cost and therefore inventing gain/loss. Unknown has to stay
            # unknown for the whole position.
            position[:basis_complete] = false
          end
        end
      rescue => e
        if symbol.present?
          unread_lots << [ security_ticker(symbol, description), currency || "USD" ]
        else
          unidentified_records += 1
        end
        not_imported << { reason: "error", id: holding_id, symbol: symbol, error: "#{e.class}: #{e.message}" }
        ctx = (defined?(symbol) && symbol.present?) ? " #{symbol}" : ""
        Rails.logger.error "Error processing SimpleFin holding#{ctx}: #{e.message}"
      end
    end

    saved_holding_ids = []
    positions.each_value do |position|
      # A lot of this position was not read, so the lots that were are not
      # the position: written, they would replace a known holding with a
      # part of it. A record no position can be tied to may be one of this
      # position's lots. The position's last row stays as it is.
      unread = (position[:lots] & unread_lots).map(&:first)
      if unread.any? || unidentified_records.positive?
        skipped = { reason: "incomplete_position", symbol: position[:security]&.ticker, currency: position[:currency], unread_lots: unread, unidentified_records: unidentified_records }
        not_imported << skipped
        Rails.logger.debug({ event: "simplefin.holding.skip" }.merge(skipped).to_json)
        next
      end

      holding = import_position(position)

      # When another provider's row already holds the position's security,
      # date and currency, import_holding writes nothing and returns that
      # row. The position's own row for the day was not saved, so the purge
      # must not run.
      if account_provider_id && holding.account_provider_id != account_provider_id
        not_imported << { reason: "other_provider_row", symbol: position[:security]&.ticker, holding_id: holding.id }
        next
      end

      saved_holding_ids << holding.id
    rescue => e
      not_imported << { reason: "import_failed", symbol: position[:security]&.ticker, error: "#{e.class}: #{e.message}" }
      Rails.logger.error "Error importing SimpleFin position #{position[:security]&.ticker}: #{e.message}"
    end

    # A position saved from this payload supersedes an earlier closure. Until
    # one is, the closure stands: see close_positions.
    simplefin_account.update_column(:holdings_closed_on, nil) if closed_before && saved_holding_ids.any?

    if not_imported.any?
      report_incomplete_payload(snapshot_date, not_imported)
      # The provider's latest rows can be the positions a closure ended, when
      # a row without a provider kept its zero row out; they are not carried.
      carry_unreported_positions_forward(snapshot_date) if first_run_of_day && !closed_before
    elsif positions.empty?
      # Every record reported an empty position, so the account holds
      # nothing, as with an explicit []. Purging alone would leave the
      # provider no row for the day, and the current holdings and the
      # balance history would then read an earlier day's positions.
      close_positions(snapshot_date)
    else
      purge_unreported_holdings(snapshot_date, saved_holding_ids)
    end
  end

  private :process_holdings

  # Whether the stored payload says the account holds nothing: an explicit
  # [], or records that are each an empty position as process_holdings
  # reads them. A record it could not read is not an empty position.
  # AccountProvider.closed_by_payload reads this for the readers, since a
  # row that is not the provider's can hold a day's slot and keep
  # close_positions from writing the zero row.
  def payload_closes_positions?
    payload = simplefin_account.raw_holdings_payload
    payload.is_a?(Array) && payload.all? { |record| empty_position_record?(record) }
  end

  private
    attr_reader :simplefin_account

    # An empty payload, or one whose every record is an empty position,
    # closes every position the provider holds: each gets a zero row on the
    # snapshot date, so the account's current holdings and the balance
    # history stop counting them, and earlier days keep their rows. A payload
    # being processed passes the date it captured, so a run that crosses
    # midnight closes the positions on the day it imported.
    def close_positions(snapshot_date = Date.current)
      return unless [ "Investment", "Crypto" ].include?(account&.accountable_type)
      provider = simplefin_account.ensure_account_provider!
      return unless provider

      # A row that is not the provider's can keep a zero row out, and the
      # payload is replaced by the next import, read or not. The closure is
      # recorded so the readers keep it until a later payload saves a
      # position (AccountProvider.closed_by_payload).
      simplefin_account.update_column(:holdings_closed_on, snapshot_date)

      if account.simplefin_account_id == simplefin_account.id
        account.holdings.where(account_provider_id: nil)
          .where("external_id ~ ?", "^simplefin_.+_[0-9]{4}-[0-9]{2}-[0-9]{2}$")
          .update_all(account_provider_id: provider.id)
      end

      holdings = account.holdings.where(account_provider: provider)
        .where("date <= ?", snapshot_date).includes(:security, :provider_security)
        .order(date: :desc, id: :asc).to_a
        .uniq { |holding| [ holding.provider_security_id || holding.security_id, holding.currency ] }

      holdings.each do |holding|
        next if holding.qty.zero? && holding.amount.zero?

        holding.with_lock do
          next unless holding.account_provider_id == provider.id

          # A row that is not this provider's keeps the slot. The readers
          # still see the provider closed: AccountProvider.closed_by_payload
          # reads the payload and holdings_closed_on.
          collision = account.holdings.find_by(security_id: holding.security_id, currency: holding.currency, date: snapshot_date)
          next if collision && collision.account_provider_id != provider.id

          closed = holding.date == snapshot_date ? holding : holding.dup
          closed.assign_attributes(
            date: snapshot_date, qty: 0, amount: 0, price: 0,
            external_id: "simplefin_closed_#{provider.id}_#{holding.provider_security_id || holding.security_id}_#{holding.currency}_#{snapshot_date}"
          )
          Holding.transaction(requires_new: true) { closed.save! }
        end
      rescue ActiveRecord::RecordNotUnique
        next
      end
    end

    # Zero shares and zero value, read as process_holdings reads a record:
    # it needs an id, a symbol or a description, neither of them malformed,
    # and a reported quantity or market value, each a readable number. A
    # negative market value is discarded, so it counts as zero next to a
    # reported quantity and as nothing without one.
    def empty_position_record?(record)
      return false unless record.is_a?(Hash) && record["id"].present?
      return false if %w[symbol description].any? { |key| malformed_identifier?(record[key]) }
      return false if record["symbol"].to_s.strip.empty? && record["description"].to_s.strip.empty?

      reported_qty = any_of(record, %w[shares quantity qty units])
      reported_market_value = any_of(record, %w[market_value current_value])
      return false if reported_qty.nil? && reported_market_value.nil?

      qty = parse_decimal(reported_qty)
      market_value = parse_decimal(reported_market_value)
      return false if qty.nil? || market_value.nil?
      return false if reported_qty.nil? && market_value.negative?

      qty.zero? && !market_value.positive?
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      simplefin_account.current_account
    end

    # Saves one combined position. The savepoint keeps a failed save from
    # aborting the surrounding transaction, so the other positions still save.
    def import_position(position)
      qty = position[:qty]
      amount = position[:amount]

      price = if qty.positive? && amount.positive?
        amount / qty
      else
        position[:fallback_price] || 0
      end

      cost_basis = if position[:basis_complete] && position[:basis_qty].positive?
        position[:basis_value] / position[:basis_qty]
      end

      # Sorted so the identifier stays stable across syncs when a provider
      # reorders lots. If the chosen lot later disappears, import_holding falls
      # back to matching on security/date/currency and updates the same row.
      external_id = position[:external_ids].sort.first

      saved = SimplefinAccount.transaction(requires_new: true) do
        import_adapter.import_holding(
          security: position[:security],
          quantity: qty,
          amount: amount,
          currency: position[:currency],
          date: position[:date],
          price: price,
          cost_basis: cost_basis,
          external_id: external_id,
          account_provider_id: simplefin_account.account_provider&.id,
          source: "simplefin",
          delete_future_holdings: false  # SimpleFin tracks each holding uniquely
        )
      end

      Rails.logger.debug({ event: "simplefin.holding.saved", account_id: account&.id, holding_id: saved.id, security_id: saved.security_id, qty: saved.qty.to_s, amount: saved.amount.to_s, currency: saved.currency, date: saved.date, external_id: saved.external_id, lots: position[:external_ids].size }.to_json)

      saved
    end

    # A position an earlier sync reported today, but this payload no longer
    # has -- sold since, or a sweep fund that settled -- would otherwise keep
    # its row for the day, and the balance history counts it.
    def purge_unreported_holdings(snapshot_date, saved_holding_ids)
      account_provider_id = simplefin_account.account_provider&.id
      return unless account_provider_id

      unreported = account.holdings
        .where(account_provider_id: account_provider_id, date: snapshot_date)
        .where.not(id: saved_holding_ids)

      # A row the user corrected -- a cost basis they locked, a security they
      # remapped -- is the only copy of the correction for the day, and the
      # adapter carries a correction over from the latest earlier row when the
      # security is reported again. Such a row is closed rather than deleted:
      # it keeps the correction at a quantity of zero, which the current
      # holdings leave out, and a later payload reporting the security reuses
      # it.
      #
      # The rows are locked before they are read: a user locking a cost basis
      # between the read and the delete would otherwise lose the lock with the
      # row. Their update waits for the run to commit.
      corrected, plain = unreported.lock.preload(:provider_security).partition do |holding|
        holding.cost_basis_locked? || holding.security_locked? || holding.security_remapped?
      end
      corrected.each do |holding|
        Holding.transaction(requires_new: true) { holding.update!(qty: 0, amount: 0, price: 0) }
      end
      deleted = account.holdings.where(id: plain.map(&:id)).delete_all

      Rails.logger.info("SimpleFin: removed #{deleted} holding(s) for #{snapshot_date} no longer reported on account #{account.id}") if deleted > 0
      Rails.logger.info("SimpleFin: closed #{corrected.size} corrected holding(s) for #{snapshot_date} no longer reported on account #{account.id}") if corrected.any?
    end

    # A payload not read in full cannot say that the positions it did not
    # save are gone, so their rows stay. On the first run of a day they have
    # no row for the day yet, and the positions that were saved would make the
    # day the provider's latest snapshot: the readers take that day's rows,
    # and the others would drop out of view. Each gets its latest earlier
    # row again, dated the snapshot day, until a payload read in full reports
    # it or closes it. A later payload reporting the position updates the
    # row, as import_holding matches it by security, date and currency.
    #
    # Only the first run of a day carries. Once a run read in full has written
    # the day, a position without a row for it is gone, and a later run that
    # could not be read in full must not bring it back.
    def carry_unreported_positions_forward(snapshot_date)
      account_provider_id = simplefin_account.account_provider&.id
      return unless account_provider_id

      rows = account.holdings.where(account_provider_id: account_provider_id)
      return unless rows.where(date: snapshot_date).exists?
      latest_earlier = rows.where("date < ?", snapshot_date).maximum(:date)
      return unless latest_earlier

      carried = 0
      rows.where(date: latest_earlier).find_each do |last|
        next if last.qty.zero? && last.amount.zero?

        # A calculated row for the day stands in for the position until the
        # provider writes one; it takes the position's values, as a save
        # through import_holding would. Another provider's row keeps the slot.
        # The row is locked as it is read, so a basis the user sets on it
        # meanwhile is reconciled rather than written over.
        row = account.holdings.lock.find_by(security_id: last.security_id, currency: last.currency, date: snapshot_date)
        next if row&.account_provider_id.present?

        position = last.attributes.except("id", "created_at", "updated_at").merge(
          "date" => snapshot_date,
          "external_id" => "simplefin_carried_#{account_provider_id}_#{last.provider_security_id || last.security_id}_#{last.currency}_#{snapshot_date}"
        )

        # The row is dated the snapshot day, and the reverse calculator reads
        # a quantity as observed on its row's date. A split that went ex since
        # the last row has changed the share count, so the row carries the
        # count after it, and the per-share values move by the inverse; the
        # value held does not change. A holding has no column for the day a
        # quantity was observed on, so the date cannot be kept instead.
        factor = split_factor_since(last, snapshot_date)
        if factor != 1
          position["qty"] = Security::Split.scale(last.qty, factor)
          position["price"] = Security::Split.unscale(last.price, factor)
          position["cost_basis"] = Security::Split.unscale(last.cost_basis, factor) if last.cost_basis
        end

        # An adopted row's cost basis goes through the reconciler, as
        # import_holding's does when it adopts a row, so a basis the user
        # locked on it stays. A basis the user locked on the last row is a
        # correction, and an unlocked row takes it over, as a new row would.
        if row && (row.cost_basis_locked? || !last.cost_basis_locked?)
          reconciled = Holding::CostBasisReconciler.reconcile(existing_holding: row, incoming_cost_basis: position["cost_basis"], incoming_source: "provider")
          position.except!("cost_basis", "cost_basis_source", "cost_basis_locked")
          position.merge!("cost_basis" => reconciled[:cost_basis], "cost_basis_source" => reconciled[:cost_basis_source]) if reconciled[:should_update]
        end

        row ||= Holding.new(account: account)
        row.assign_attributes(position)
        Holding.transaction(requires_new: true) { row.save! }
        carried += 1
      rescue ActiveRecord::RecordNotUnique
        next
      end

      Rails.logger.info("SimpleFin: carried #{carried} holding(s) from #{latest_earlier} to #{snapshot_date} the payload did not report on account #{account.id}") if carried > 0
    end

    # The product of the ratios of the splits of the holding's security that
    # went ex after its date, up to the snapshot day: 1 when there were none.
    def split_factor_since(holding, snapshot_date)
      Security::Split.where(security_id: holding.security_id, ex_date: (holding.date + 1)..snapshot_date)
        .reduce(Rational(1)) { |factor, split| factor * split.ratio }
    end

    def report_incomplete_payload(snapshot_date, not_imported)
      Rails.logger.warn("SimpleFin: #{not_imported.size} holding record(s) not imported for account #{account.id}; keeping #{snapshot_date} holdings the payload did not report")

      DebugLogEntry.capture(
        category: "provider_sync_warning",
        level: "warn",
        message: "SimpleFIN holdings payload not fully imported; kept #{snapshot_date} holdings it did not report",
        source: self.class.name,
        provider_key: "simplefin",
        account: account,
        account_provider: simplefin_account.account_provider,
        metadata: {
          simplefin_account_id: simplefin_account.id,
          snapshot_date: snapshot_date,
          not_imported_count: not_imported.size,
          not_imported: not_imported.first(20)
        }
      )
    end

    def holdings_data
      # Use the dedicated raw_holdings_payload field
      simplefin_account.raw_holdings_payload || []
    end

    def cost_basis_from(simplefin_holding)
      %w[cost_basis basis total_cost value].each do |key|
        raw = simplefin_holding[key]
        next if raw.nil? || raw.to_s.strip.empty?

        return [ parse_decimal(raw), key ]
      end

      [ nil, nil ]
    end

    # Sure stores holding cost_basis as per-share average cost. SimpleFIN
    # brokerages are inconsistent about which field carries which shape:
    #
    #   - total_cost / value: always a total position cost per the SimpleFIN
    #     spec and observed payloads; divide by qty unconditionally.
    #   - cost_basis / basis: the spec calls this per-share, and most
    #     brokerages comply. Keep these values unchanged by default.
    #
    # Exception: a small allowlist of brokerages (Vanguard, Fidelity, Schwab)
    # is known to populate cost_basis with the total position cost in
    # violation of the spec (#1718, #1182, #2626). For those connections
    # only, divide by qty.
    #
    # An earlier revision of this fix used a magnitude heuristic
    # (share_price × √qty midpoint). It was withdrawn because a legitimate
    # per-share basis on a holding with a large unrealized loss
    # (e.g. 100 shares with basis $100 now worth $5) trips the midpoint and
    # gets mis-divided to $1/share — corrupting compliant providers. The
    # allowlist trades some manual maintenance for that safety.
    def normalize_cost_basis(raw_cost_basis, qty, source_key, total_basis_institution = false)
      return nil if raw_cost_basis.nil?

      if %w[total_cost value].include?(source_key) ||
         (total_basis_institution && %w[cost_basis basis].include?(source_key))
        return nil unless qty.to_d.positive?
        return raw_cost_basis / qty
      end

      raw_cost_basis
    end

    # Institutions known to populate the SimpleFIN `cost_basis` / `basis`
    # field with the total position cost rather than the per-share value the
    # spec requires. Matched as case-insensitive substrings against the
    # account's stored org name and domain.
    TOTAL_BASIS_INSTITUTIONS = %w[vanguard fidelity schwab etrade e*trade].freeze

    def institution_reports_total_basis?
      org = simplefin_account.respond_to?(:org_data) ? simplefin_account.org_data : nil
      return false if org.blank?

      candidates = [ org["name"], org[:name], org["domain"], org[:domain] ].compact.map(&:to_s).map(&:downcase)
      return false if candidates.empty?

      TOTAL_BASIS_INSTITUTIONS.any? { |needle| candidates.any? { |c| c.include?(needle) } }
    end

    # The ticker resolve_security resolves a symbol as. Crypto tickers get a
    # distinct namespace so they don't collide with equities.
    def security_ticker(symbol, description)
      sym = symbol.to_s.upcase
      is_crypto_account = account&.accountable_type == "Crypto" || simplefin_account.name.to_s.downcase.include?("crypto")
      is_crypto_symbol  = %w[BTC ETH SOL DOGE LTC BCH].include?(sym)
      mentions_crypto   = description.to_s.downcase.include?("crypto")

      if !sym.include?(":") && (is_crypto_account || is_crypto_symbol || mentions_crypto)
        "CRYPTO:#{sym}"
      else
        sym
      end
    end

    def resolve_security(symbol, description)
      sym = security_ticker(symbol, description)

      # Custom tickers (from holdings without symbols) should always be offline
      is_custom = sym.start_with?("CUSTOM:")

      # Use Security::Resolver to find or create the security, but be resilient
      begin
        if is_custom
          # Skip resolver for custom tickers - create offline security directly
          raise "Custom ticker - skipping resolver"
        end
        Security::Resolver.new(sym).resolve
      rescue => e
        # If provider search fails or any unexpected error occurs, fall back to an offline security
        Rails.logger.warn "SimpleFin: resolver failed for symbol=#{sym}: #{e.class} - #{e.message}; falling back to offline security" unless is_custom
        Security.find_or_initialize_by(ticker: sym).tap do |sec|
          sec.offline = true if sec.respond_to?(:offline) && sec.offline != true
          sec.name = description.presence if sec.name.blank? && description.present?
          sec.save! if sec.changed?
        end
      end
    end

    def parse_holding_date(created_timestamp)
      return nil unless created_timestamp

      case created_timestamp
      when Integer
        Time.at(created_timestamp).to_date
      when String
        Date.parse(created_timestamp)
      else
        nil
      end
    rescue ArgumentError => e
      Rails.logger.error "Failed to parse SimpleFin holding date #{created_timestamp}: #{e.message}"
      nil
    end

    # Returns the first non-empty value for any of the provided keys in the given hash
    def any_of(hash, keys)
      return nil unless hash.respond_to?(:[])
      Array(keys).each do |k|
        # Support symbol or string keys
        v = hash[k]
        v = hash[k.to_s] if v.nil?
        v = hash[k.to_sym] if v.nil?
        return v if !v.nil? && v.to_s.strip != ""
      end
      nil
    end

    # A ticker or description is a string, or a number sent unquoted. Read
    # with to_s, false or an array would name a position of its own.
    def malformed_identifier?(value)
      !value.nil? && !value.is_a?(String) && !value.is_a?(Numeric)
    end

    # Blank is zero. A value that is present but is not a finite number
    # returns nil, so a caller can tell "reported zero" from "unreadable".
    # Only a string or a number is read: false, an array or a hash is not a
    # number, and Rails calls false and an empty array blank, so a value of
    # that kind must not be let through to the first line and read as zero.
    def parse_decimal(value)
      return 0 if value.nil? || (value.is_a?(String) && value.strip.empty?)

      number = case value
      when String
        BigDecimal(value)
      when Numeric
        BigDecimal(value.to_s)
      end

      return number if number&.finite?

      Rails.logger.error "Failed to parse SimpleFin decimal value #{value.inspect}"
      nil
    rescue ArgumentError, TypeError => e
      Rails.logger.error "Failed to parse SimpleFin decimal value #{value.inspect}: #{e.message}"
      nil
    end
end
