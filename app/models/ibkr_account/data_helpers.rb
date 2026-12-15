module IbkrAccount::DataHelpers
  extend ActiveSupport::Concern

  # IBKR quotes a bond as a percentage of its face value, and a bond's position
  # or trade quantity is that face value; its multiplier (0.01) relates the two.
  # Sure counts every bond in units of 100 face, the unit its price is quoted
  # per, so the price reads as IBKR quotes it and quantity x price is its value.
  #
  # The unit is fixed rather than decided from the report. A sync imports only
  # its own window and never rescales a trade stored by an earlier one, so a
  # unit that depended on the rows of the current report could differ from the
  # unit a bond's earlier trades were stored in. What does depend on the row is
  # the price: it is the one that makes quantity x price the value IBKR reports
  # for the row (see #price_scale). That is the quoted price for an ordinary
  # bond, and carries an inflation index ratio, a pool factor or a quote per
  # unit instead of per 100 face into the price for any other.
  BOND_MULTIPLIER = BigDecimal("0.01")

  # How far a bond's price may sit from the quoted one, as a share of it,
  # before the row is reported. The reported value is rounded to cents, so a
  # lot of a few units can be reported from rounding alone.
  BOND_PRICE_TOLERANCE = BigDecimal("0.001")

  # A bond is tracked under this prefix, its IBKR symbol and its contract id
  # (conid), as "BOND:<symbol>:<conid>". Trades carry no ISIN, and two bonds
  # can share a symbol, so the conid keeps them apart. The prefix keeps a bond
  # off a listed security that shares the symbol, and off that security's prices.
  BOND_TICKER_PREFIX = "BOND:"

  # No price provider quotes a bond per 100 face, so a bond is offline and
  # valued at IBKR's mark and trade prices. The reason says which flow set it.
  BOND_OFFLINE_REASON = "ibkr_bond"

  # IBKR's code for a listing's primary exchange (the Flex "Listing Exchange"
  # field, listingExchange) and the ISO 10383 MIC Sure stores for it. A trade's
  # "Exchange" field is where it was executed (SMART, IEX, a dark pool), not
  # the listing, so it is never read. A code missing here resolves as a row
  # without an exchange does.
  LISTING_EXCHANGE_MICS = {
    "NASDAQ" => "XNAS",
    "NYSE" => "XNYS",
    "ARCA" => "ARCX",
    "AMEX" => "XASE",
    "BATS" => "BATS",
    "IEX" => "IEXG",
    "TSE" => "XTSE",
    "VENTURE" => "XTSX",
    "AEB" => "XAMS",
    "SBF" => "XPAR",
    "ENEXT.BE" => "XBRU",
    "BVL" => "XLIS",
    "EBS" => "XSWX",
    "IBIS" => "XETR",
    "IBIS2" => "XETR",
    "FWB" => "XFRA",
    "FWB2" => "XFRA",
    "LSE" => "XLON",
    "LSEETF" => "XLON",
    "BVME" => "XMIL",
    "BM" => "XMAD",
    "SFB" => "XSTO",
    "TSEJ" => "XTKS",
    "SEHK" => "XHKG",
    "ASX" => "XASX"
  }.freeze

  private

    def parse_decimal(value)
      return nil if value.nil?

      normalized = value.is_a?(String) ? value.delete(",").strip : value.to_s
      return nil if normalized.blank? || normalized == "-"

      # Convert accounting parentheses notation: "(1234.56)" → "-1234.56"
      normalized = "-#{normalized[1..-2]}" if normalized.start_with?("(") && normalized.end_with?(")")

      BigDecimal(normalized)
    rescue ArgumentError
      nil
    end

    def parse_date(value)
      return nil if value.blank?

      case value
      when Date
        value
      when Time, DateTime, ActiveSupport::TimeWithZone
        value.to_date
      else
        normalized = value.to_s.tr(";", " ")
        Time.zone.parse(normalized)&.to_date || Date.parse(normalized)
      end
    rescue ArgumentError, TypeError
      nil
    end

    def parse_datetime(value)
      return nil if value.blank?

      case value
      when Time, DateTime, ActiveSupport::TimeWithZone
        value.in_time_zone
      when Date
        value.in_time_zone
      else
        Time.zone.parse(value.to_s.tr(";", " "))
      end
    rescue ArgumentError, TypeError
      nil
    end

    def resolve_security(row)
      data = row.with_indifferent_access
      return resolve_bond_security(data) if bond?(data)

      ticker = data[:symbol].to_s.strip.upcase
      return nil if ticker.blank?

      mic = listing_exchange_mic(data)
      category = asset_category(data)
      conid = data[:conid].to_s.strip.presence
      currency = extract_currency(data)
      security = begin
        existing_security_for(ticker, mic, category, conid, currency) || create_security_from_row(ticker, mic)
      rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
        existing_security_for(ticker, mic, category, conid, currency)
      end
      if security && mic.present?
        move_listing_history_onto(security, data, ticker, mic, category)
      end
      security
    end

    def listing_exchange_mic(row)
      LISTING_EXCHANGE_MICS[row.with_indifferent_access[:listing_exchange].to_s.strip.upcase]
    end

    # Securities are unique per ticker and exchange, so a ticker can have a row
    # without an exchange (what this import created before it read the listing)
    # beside rows on exchanges (a CSV import or another provider). The pick has
    # to be the same on every sync, or a position moves between them.
    def existing_security_for(ticker, mic, category = nil, conid = nil, currency = nil)
      if mic.present?
        Security.find_by_ticker_and_exchange(ticker: ticker, exchange_operating_mic: mic) ||
          adopt_security_without_exchange(ticker, mic, category, conid, currency)
      else
        held_security_for(ticker, conid) || preferred_security_for(ticker)
      end
    end

    # A query that starts reporting the listing would otherwise move the
    # account's position off the row its history is on. That row is given the
    # exchange instead, but only when nothing but this IBKR connection holds or
    # trades it (securities are shared across families and providers), and only
    # when the account's report puts the ticker on a single exchange and IBKR
    # never reported it in another currency or for another contract than the
    # one being resolved: a row that held two listings belongs to neither. The row is locked and checked again, so a concurrent
    # sync that gave it another exchange, or another user that started using it,
    # keeps it. A row deleted meanwhile is not adoptable.
    def adopt_security_without_exchange(ticker, mic, category = nil, conid = nil, currency = nil)
      security = Security.where("UPPER(ticker) = ?", ticker).where(exchange_operating_mic: [ nil, "" ]).first
      return nil unless security && adoptable?(security, conid, currency)
      return nil if reported_listing_mics(ticker, category).size > 1

      # The account first, as a remap and the history move take it, then the
      # row; the evidence is read again under both.
      adopted = Security.transaction(requires_new: true) do
        Account.where(id: ibkr_linked_account.id).lock.pick(:id)
        security.lock!
        next false unless adoptable?(security, conid, currency)

        current = security.exchange_operating_mic
        if current.blank?
          security.update!(exchange_operating_mic: mic)
          true
        else
          Security.canonical_exchange_operating_mic(current) == mic
        end
      end
      security if adopted
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def adoptable?(security, conid, currency)
      return false unless used_only_by_this_connection?(security)
      # A row the user remapped a holding onto is their choice of security,
      # which naming it after a listing would change.
      return false if ibkr_linked_account.holdings.where(security_id: security.id, security_locked: true).exists?

      currencies = ibkr_currencies(security)
      return false if currencies.size > 1 || (currency && currencies.any? && currencies != [ currency ])

      stored = held_contracts(ibkr_linked_account.holdings.where(security_id: security.id, account_provider_id: @ibkr_account.account_provider&.id))
      !(stored.size > 1 || (conid && stored.any? && stored != [ conid ]))
    end

    # The row this account's latest IBKR holding of the ticker is on, so a
    # report without the listing keeps a position where it is: that contract's
    # holding first (its conid is in the external id), so a ticker split into
    # listings keeps each contract on its own row, then any of the ticker's. Another
    # provider's holding in the same account is not followed: its row is not
    # IBKR's, and importing onto it would collide with that provider's holding.
    def held_security_for(ticker, conid = nil)
      account = ibkr_linked_account
      return nil unless account

      security_id = conid && contract_held_security_id(account, ticker, conid)
      security_id ||= account.holdings
        .where(account_provider_id: [ @ibkr_account.account_provider&.id, nil ].uniq)
        .joins(:security)
        .where("UPPER(securities.ticker) = ?", ticker)
        .order(date: :desc, id: :asc)
        .pick(:security_id)

      security_id && Security.find_by(id: security_id)
    end

    # The row of the contract's latest holding, unless that holding sits on a
    # row without an exchange because the contract's listed row was taken that
    # day: placed there for the day, it makes the listing no less the
    # contract's.
    def contract_held_security_id(account, ticker, conid)
      rows = account.holdings
        .where(account_provider_id: @ibkr_account.account_provider&.id)
        .where("holdings.external_id LIKE ?", "#{Holding.sanitize_sql_like("ibkr_#{@ibkr_account.ibkr_account_id}_#{conid}_")}%")
        .joins(:security)
        .where("UPPER(securities.ticker) = ?", ticker)
        .order(date: :desc, id: :asc)
        .pluck(:security_id, :date, :currency, Arel.sql("NULLIF(securities.exchange_operating_mic, '') IS NOT NULL"))
      latest_id, latest_date, latest_currency, latest_listed = rows.first
      return latest_id if latest_id.nil? || latest_listed

      listed_id = rows.find { |*, listed| listed }&.first
      taken = listed_id && account.holdings.exists?(security_id: listed_id, date: latest_date, currency: latest_currency)
      taken ? listed_id : latest_id
    end

    # The row without an exchange first, as this import has always created
    # them, then a fixed order over the listed rows.
    def preferred_security_for(ticker)
      Security.where("UPPER(ticker) = ?", ticker)
        .order(
          Arel.sql("NULLIF(exchange_operating_mic, '') IS NOT NULL"),
          :offline,
          Arel.sql("price_provider IS NULL"),
          :created_at,
          :id
        )
        .first
    end

    # Holdings count when IBKR imported them or they were calculated from the
    # account's trades; trades count only when IBKR imported them. A manual or
    # CSV trade on the row is the user's own pick of that security, which an
    # exchange IBKR reports must not relabel, and anything else is another
    # user's or provider's.
    def used_only_by_this_connection?(security)
      account = ibkr_linked_account
      return false unless account

      own_provider_ids = [ @ibkr_account.account_provider&.id, nil ].uniq
      holdings = Holding.where(security_id: security.id)
      trade_entries = Entry.where(entryable_type: "Trade", entryable_id: Trade.where(security_id: security.id).select(:id))

      used_here = holdings.where(account_id: account.id).exists? || trade_entries.where(account_id: account.id).exists?
      return false unless used_here

      # A row any remap came from, this connection's included, is where its
      # reset returns the holding, which naming the row after a listing would
      # send to that listing.
      remap_origins = Holding.where(provider_security_id: security.id).where.not(security_id: security.id)

      !holdings.where.not(account_id: account.id).exists? &&
        !holdings.where(account_id: account.id).where.not(account_provider_id: own_provider_ids).exists? &&
        !remap_origins.exists? &&
        !trade_entries.where.not(account_id: account.id).exists? &&
        !trade_entries.where(account_id: account.id).where("entries.source IS DISTINCT FROM ?", "ibkr").exists?
    end

    # A row IBKR reported in more than one currency for this account carries
    # several listings' history, even once the report shows only one of them.
    # The evidence is IBKR's own holdings and trades, both in the listing's
    # currency; a trade's own currency, since an edit can change its entry's. Calculated holdings are valued in the account's currency, which
    # says nothing about the listing, so they don't count.
    def ibkr_currencies(security)
      account = ibkr_linked_account
      holding_currencies = account.holdings
        .where(security_id: security.id, account_provider_id: @ibkr_account.account_provider&.id)
        .distinct
        .pluck(:currency)
      trade_currencies = Trade
        .where(security_id: security.id)
        .where(id: account.entries.where(source: "ibkr", entryable_type: "Trade").select(:entryable_id))
        .distinct
        .pluck(:currency)

      (holding_currencies + trade_currencies).compact.map(&:upcase).uniq
    end

    # The exchanges the account's report lists the ticker on, in `currency`
    # when given (a row without one could be in it). Rows of the same asset
    # category only, so an unrelated instrument that shares the symbol does
    # not count as a second listing. A listing that is not mapped is :unknown,
    # and so is a blank one in a section whose query has the field, since
    # either could be another exchange. A section whose query leaves the
    # field out says nothing.
    def reported_listing_mics(ticker, category = nil, currency: nil)
      return [] unless @ibkr_account

      report_sections.flat_map do |reports_listings, rows_by_ticker|
        rows_by_ticker.fetch(ticker, [])
          .select { |row| category.blank? || asset_category(row) == category }
          .select { |row| currency.nil? || [ nil, currency ].include?(extract_currency(row)) }
          .filter_map do |row|
            if row[:listing_exchange].present?
              listing_exchange_mic(row) || :unknown
            elsif reports_listings
              :unknown
            end
          end
      end.uniq
    end

    # The report's positions and trades by ticker, each section with whether
    # its query has the listing field. Built once per payload, as every
    # security of a sync reads them.
    def report_sections
      key = [ @ibkr_account.raw_holdings_payload.object_id, @ibkr_account.raw_activities_payload.object_id ]
      return @report_sections if @report_sections_key == key

      @report_sections_key = key
      @report_sections = [ raw_position_rows, raw_trade_rows ].map do |rows|
        [ rows.any? { |row| row.key?(:listing_exchange) }, rows.group_by { |row| row[:symbol].to_s.strip.upcase } ]
      end
    end

    # A listed row other than the one this import used before it read the
    # listing (adoption declined it, another import created it, or the
    # contract sat on another listing of the ticker) starts without the
    # account's history, so the reverse calculation would start
    # from zero and count the earlier buys against the position. This
    # connection's own trades and holdings of the listing move to it, in the
    # listing's currency, with the lots derived from those trades and the
    # provider identity of the holdings. Manual and CSV trades, holdings the
    # user remapped, and other providers' and other accounts' data stay.
    #
    # Trades carry no contract, so the history is the listing's only when
    # both the report and the stored holdings say so: the report lists the
    # ticker in that currency on this exchange alone, every row of it with a
    # known listing, and IBKR's holdings of the ticker on the old row in that
    # currency were all of this contract. The holdings persist across reports,
    # so history that two contracts shared stays put after one of them leaves
    # the report. The account's calculated holdings follow only when nothing
    # of the account's is left on the old row.
    def move_listing_history_onto(security, data, ticker, mic, category)
      account = ibkr_linked_account
      provider_id = account && @ibkr_account.account_provider&.id
      currency = extract_currency(data)
      conid = data[:conid].to_s.strip
      return unless provider_id && currency.present? && conid.present?

      @listing_history_checked ||= Set.new
      return unless @listing_history_checked.add?([ security.id, currency, conid ])

      previous = contract_security(ticker, conid, currency, provider_id, except: security) ||
        Security.where("UPPER(ticker) = ?", ticker)
          .where(exchange_operating_mic: [ nil, "" ])
          .where.not(id: security.id)
          .first
      return unless previous

      contract_holdings = account.holdings.where(security_id: previous.id, account_provider_id: provider_id)
        .where("UPPER(holdings.currency) = ?", currency)
      other_listings = reported_listing_mics(ticker, category, currency: currency) - [ mic ]
      unless other_listings.empty?
        # Another named listing of the ticker may be where this history
        # belongs, so it stays with this contract's later rows. A row that
        # names none leaves the question open, unless another row names one.
        hold_listing_history_back(contract_holdings, conid, currency, previous, security) if (other_listings - [ :unknown ]).any?
        return
      end

      ibkr_trade_ids = account.entries.where(source: "ibkr", entryable_type: "Trade").select(:entryable_id)
      trade_ids = Trade.where(security_id: previous.id, id: ibkr_trade_ids)
        .where("UPPER(trades.currency) = ?", currency)
        .pluck(:id)
      return if trade_ids.empty? && !contract_holdings.exists?
      unless movable_contract_history?(contract_holdings, conid, previous, security, trade_ids)
        return hold_listing_history_back(contract_holdings, conid, currency, previous, security)
      end

      moved = Security.transaction(requires_new: true) do
        now = Time.current
        # The account first, as a remap takes it, so the two run one after the
        # other instead of each holding rows the other waits for. The holdings
        # are read again under it, and the ones the move meets stay locked to
        # its end: a remap, another contract's snapshot or a cost basis saved
        # meanwhile keeps the history where it is.
        Account.where(id: account.id).lock.pick(:id)
        next false unless movable_contract_history?(contract_holdings, conid, previous, security, trade_ids, lock: true)

        # Locked and read again: a trade the user moved meanwhile stays where
        # they put it, and so do its lots.
        moved_ids = Trade.where(id: trade_ids, security_id: previous.id).lock.pluck(:id)
        Trade.where(id: moved_ids).update_all(security_id: security.id, updated_at: now)
        account.holding_lots
          .where(security_id: previous.id, source_entry_id: account.entries.where(entryable_type: "Trade", entryable_id: moved_ids).select(:id))
          .update_all(security_id: security.id, updated_at: now)
        left_behind = move_holdings_onto(contract_holdings, security, contract: conid)[:staying]
        calculated = calculated_history_to_follow(previous)
        left_behind += move_holdings_onto(calculated, security, contract: conid)[:staying] if calculated
        # The history moves whole or not at all.
        raise ActiveRecord::Rollback if left_behind.any?

        true
      end
      hold_listing_history_back(contract_holdings, conid, currency, previous, security) unless moved
    end

    # The contract's history stayed on its old row, so the contract's trades
    # and snapshots imported after stay with it there. Only a contract with
    # snapshots of its own there, and none on the listing yet, has history
    # held back: one with snapshots on the listing has its history there,
    # and a snapshot placed on the old row while the listing was taken does
    # not pull its trades away from it.
    def hold_listing_history_back(contract_holdings, conid, currency, previous, listing)
      return unless held_contracts(contract_holdings).include?(conid)

      on_listing = ibkr_linked_account.holdings.where(security_id: listing.id, account_provider_id: @ibkr_account.account_provider&.id)
        .where("holdings.external_id LIKE ?", "#{Holding.sanitize_sql_like("ibkr_#{@ibkr_account.ibkr_account_id}_#{conid}_")}%")
      return if on_listing.exists?

      (@listing_history_kept ||= {})[[ conid.to_s.strip, currency ]] = previous
      nil
    end

    # The row the contract's history stayed on, or nil when it moved or was
    # never held back.
    def kept_listing_history_security(conid, currency)
      @listing_history_kept&.dig([ conid.to_s.strip, currency ])
    end

    # The row this contract's latest IBKR holding in the currency is on, when
    # that is not the listing's: the import put it there by ticker before it
    # read the listing, on a row without an exchange or on another listing
    # of the ticker that was the only one then.
    def contract_security(ticker, conid, currency, provider_id, except:)
      security_id = ibkr_linked_account.holdings
        .where(account_provider_id: provider_id)
        .where("holdings.external_id LIKE ?", "#{Holding.sanitize_sql_like("ibkr_#{@ibkr_account.ibkr_account_id}_#{conid}_")}%")
        .where("UPPER(holdings.currency) = ?", currency)
        .where.not(security_id: except.id)
        .joins(:security)
        .where("UPPER(securities.ticker) = ?", ticker)
        .order(date: :desc, id: :asc)
        .pick(:security_id)
      security_id && Security.find_by(id: security_id)
    end

    # What the checks have decided so far. A row that fails restores what was
    # decided before it, so a move rolled back with it is tried again while
    # the decisions of rows that committed stand.
    def listing_history_state
      [ @listing_history_checked&.dup, @listing_history_kept&.dup ]
    end

    def restore_listing_history_state(state)
      @listing_history_checked, @listing_history_kept = state
    end

    # IBKR's holdings of the ticker on the old row were all of this contract,
    # none was remapped there by the user, who keeps its history there, and
    # the listing holds no other contract's snapshot on any of their days,
    # which the move would meet as the same position. Every snapshot and the
    # calculated holdings that would follow must be able to move: one left
    # behind would split the history from the trades.
    def movable_contract_history?(contract_holdings, conid, previous, destination, trade_ids, lock: false)
      return false unless held_contracts(contract_holdings) == [ conid ]
      return false if contract_holdings.where(security_locked: true).exists?

      following = calculated_history_to_follow(previous, except_trades: trade_ids, except_holdings: contract_holdings)
      keys = (contract_holdings.pluck(:date, :currency) + (following&.pluck(:date, :currency) || [])).to_set
      facing = ibkr_linked_account.holdings
        .where(security_id: destination.id, account_provider_id: @ibkr_account.account_provider&.id)
        .where(date: keys.map(&:first).uniq)
        .pluck(:external_id, :date, :currency)
        .select { |_, date, currency| keys.include?([ date, currency ]) }
      return false unless (facing.map { |external_id, date, currency| held_contract(external_id, date, currency) } - [ conid, :unknown ]).empty?
      return false if holding_collision_plan(contract_holdings, destination, contract: conid, lock: lock)[:staying].any?

      following.nil? || holding_collision_plan(following, destination, contract: conid, lock: lock)[:staying].empty?
    end

    # The account's unlocked calculated holdings on the old row, when nothing
    # else of the account's is left there (after the given trades and
    # snapshots move): they are the moved history's. Nil when they stay.
    def calculated_history_to_follow(previous, except_trades: [], except_holdings: nil)
      account = ibkr_linked_account
      trades_left = Trade.where(security_id: previous, id: account.entries.where(entryable_type: "Trade").select(:entryable_id))
        .where.not(id: except_trades)
      snapshots_left = account.holdings.where(security_id: previous).where.not(account_provider_id: nil)
      snapshots_left = snapshots_left.where.not(id: except_holdings.select(:id)) if except_holdings
      return if trades_left.exists? || snapshots_left.exists?

      account.holdings.where(security_id: previous, account_provider_id: nil, security_locked: false)
    end

    # The contracts (IBKR conids) the holdings were imported for, read from
    # their external ids. A holding without a readable one counts as unknown.
    def held_contracts(holdings)
      holdings.pluck(:external_id, :date, :currency).map { |external_id, date, currency| held_contract(external_id, date, currency) }.uniq
    end

    def held_contract(external_id, date, currency)
      prefix = "ibkr_#{@ibkr_account.ibkr_account_id}_"
      suffix = "_#{date.iso8601}_#{currency}"
      id = external_id.to_s
      id.start_with?(prefix) && id.end_with?(suffix) ? id.delete_prefix(prefix).delete_suffix(suffix) : :unknown
    end

    # A holding the new row already has for the date and currency is the
    # same position, so one of the two goes. Of two IBKR snapshots the listed
    # row's is kept: it was imported under the listing, so after the one the
    # old row got. A provider snapshot replaces a calculated holding, which it
    # shadows. When the user locked that one (a remap or a cost basis they
    # entered), the locked row takes the snapshot's figures and identity, as
    # an import of the date does, and keeps its locks. A cost basis the user
    # entered on a holding that goes is carried to the one kept, when that
    # has none of its own; a calculated one that cannot carry it stays where
    # it is, as does anything facing another provider's or another contract's
    # snapshot (a calculated holding counts as `contract`'s), or a row the
    # user remapped there from another position. The rows are locked first,
    # so a cost basis saved meanwhile is not lost.
    def move_holdings_onto(holdings, security, contract: nil)
      plan = holding_collision_plan(holdings, security, contract: contract, lock: true)
      plan[:carries].each { |from, to| carry_cost_basis_lock(from: from, to: to) }
      Holding.where(id: plan[:stale]).delete_all
      plan[:claims].each { |id, kept_id, kept_cost_locked| claim_locked_holding(from: id, to: kept_id, with_cost_basis: !kept_cost_locked) }

      previous_ids = holdings.distinct.pluck(:security_id)
      holdings.where.not(id: plan[:staying]).update_all([ <<~SQL.squish, security.id, previous_ids, security.id ])
        security_id = ?,
        provider_security_id = CASE WHEN provider_security_id IN (?) THEN ? ELSE provider_security_id END
      SQL
      plan
    end

    # What moving the holdings onto the security does with each one that
    # meets a holding there for its date and currency: which stay, which of
    # the two goes as stale, which snapshot a locked row claims, and which
    # cost basis lock is carried. Read alone, it tells whether a move would
    # leave anything behind.
    def holding_collision_plan(holdings, security, contract:, lock: false)
      scope = holdings
        .joins(Holding.sanitize_sql_array([ <<~SQL.squish, security.id ]))
          INNER JOIN holdings kept ON kept.security_id = ? AND kept.account_id = holdings.account_id
            AND kept.date = holdings.date AND kept.currency = holdings.currency
        SQL
      scope = scope.lock if lock
      collisions = scope.pluck(
        "holdings.id", "holdings.account_provider_id", "holdings.cost_basis_locked",
        "kept.id", "kept.account_provider_id", Arel.sql("kept.security_locked OR kept.cost_basis_locked"), "kept.cost_basis_locked",
        Arel.sql("kept.security_locked AND kept.provider_security_id IS NOT NULL AND kept.provider_security_id NOT IN (holdings.security_id, kept.security_id)"),
        "holdings.external_id", "kept.external_id", "holdings.date", "holdings.currency", "holdings.cost_basis_carried"
      )

      plan = { staying: [], stale: [], claims: [], carries: [] }
      collisions.each do |id, provider_id, cost_locked, kept_id, kept_provider_id, kept_locked, kept_cost_locked, kept_remapped_elsewhere, external_id, kept_external_id, date, currency, cost_carried|
        if provider_id.present? && kept_provider_id.present? &&
            (provider_id != kept_provider_id || other_contract?(external_id, kept_external_id, date, currency))
          plan[:staying] << id
        elsif provider_id.nil? && kept_provider_id.present? &&
            (kept_provider_id != @ibkr_account.account_provider&.id ||
              (contract && [ contract, :unknown ].exclude?(held_contract(kept_external_id, date, currency))))
          # A calculated holding moves with the contract whose history is
          # moving, so another provider's or contract's snapshot does not
          # take its place.
          plan[:staying] << id
        elsif kept_remapped_elsewhere
          plan[:staying] << id
        elsif provider_id.present? && kept_provider_id.nil? && !kept_locked
          plan[:stale] << kept_id
        elsif provider_id.present? && kept_provider_id.nil?
          plan[:claims] << [ id, kept_id, kept_cost_locked ]
        elsif cost_locked && kept_cost_locked && provider_id.nil?
          plan[:staying] << id
        else
          # A lock carried from an earlier day is a copy: the user's own one
          # stays on that day's row, and a copy here would outlive it.
          plan[:carries] << [ id, kept_id ] if cost_locked && !cost_carried && !kept_cost_locked
          plan[:stale] << id
        end
      end
      plan
    end

    # Two snapshots of one provider for the same day are of two contracts
    # when both external ids name one and the names differ.
    def other_contract?(external_id, kept_external_id, date, currency)
      contracts = [ held_contract(external_id, date, currency), held_contract(kept_external_id, date, currency) ]
      contracts.exclude?(:unknown) && contracts.uniq.size > 1
    end

    COST_BASIS_LOCK_COLUMNS = %w[
      cost_basis cost_basis_source cost_basis_locked cost_basis_carried
      cost_basis_locked_at cost_basis_locked_qty cost_basis_locked_unit_cost
    ].freeze

    SNAPSHOT_COLUMNS = %w[qty price amount price_at_parity account_provider_id].freeze

    # The snapshot's figures and provider go onto the locked row, then its
    # external id once the snapshot is gone (the id is unique per account).
    def claim_locked_holding(from:, to:, with_cost_basis:)
      columns = SNAPSHOT_COLUMNS + (with_cost_basis ? COST_BASIS_LOCK_COLUMNS : [])
      copy_holding_columns(columns, from: from, to: to)
      external_id = Holding.where(id: from).pick(:external_id)
      Holding.where(id: from).delete_all
      Holding.where(id: to).update_all(external_id: external_id)
    end

    def carry_cost_basis_lock(from:, to:)
      copy_holding_columns(COST_BASIS_LOCK_COLUMNS, from: from, to: to)
    end

    def copy_holding_columns(columns, from:, to:)
      assignments = columns.map { |column| "#{column} = source.#{column}" }.join(", ")
      Holding.connection.exec_update(Holding.sanitize_sql_array([
        "UPDATE holdings SET #{assignments}, updated_at = ? FROM holdings source WHERE holdings.id = ? AND source.id = ?",
        Time.current, to, from
      ]))
    end

    def ibkr_linked_account
      @ibkr_account&.current_account
    end

    def trade_date_for(row)
      data = row.with_indifferent_access
      parsed_trade_date = parse_date(data[:trade_date])
      return parsed_trade_date if parsed_trade_date

      Rails.logger.warn(
        "IbkrAccount::DataHelpers - Missing or invalid trade_date, falling back to Date.current. " \
        "trade_id=#{data[:trade_id].inspect}"
      )
      Date.current
    end

    def extract_currency(row, fallback: nil)
      value = row.with_indifferent_access[:currency]
      value.present? ? value.to_s.upcase : fallback
    end

    # The savepoint keeps a lost create race from aborting the import around it.
    def create_security_from_row(ticker, mic = nil)
      Security.transaction(requires_new: true) do
        Security.create!(ticker: ticker, name: ticker, exchange_operating_mic: mic)
      end
    end

    def bond?(row)
      asset_category(row) == "BOND"
    end

    # What one unit of the row's quantity counts as in Sure: a bond's face
    # value counts per 100 face, anything else as IBKR reports it.
    def quantity_multiplier(row)
      bond?(row) ? BOND_MULTIPLIER : BigDecimal("1")
    end

    # What a bond row's quoted price is multiplied by so that quantity x price
    # x 0.01 is the value the row reports (positionValue for a position,
    # proceeds or tradeMoney for a trade): 1 for a row quoted per 100 face, 100
    # for one quoted per unit, the index ratio or pool factor for a principal-
    # adjusted bond. Accrued interest is booked as its own cash row (see the
    # fixture), and the trade and position values are taken to be clean, so the
    # quoted price is not moved by it. If a value does include some, it is
    # carried into the price, a small deviation. 1 for a row with no usable
    # value, and for anything but a bond.
    def price_scale(row)
      return BigDecimal("1") unless bond?(row)

      data = row.with_indifferent_access
      quantity = parse_decimal(data[:position] || data[:quantity])
      price = parse_decimal(data[:mark_price] || data[:trade_price])
      value = [ data[:position_value], data[:proceeds], data[:trade_money] ]
        .filter_map { |v| parse_decimal(v) }.find { |v| v.finite? && !v.zero? }
      return BigDecimal("1") unless quantity&.finite? && price&.finite? && value && !quantity.zero? && !price.zero?

      scale = value.abs / (quantity.abs * BOND_MULTIPLIER * price.abs)
      scale.finite? && scale.positive? ? scale : BigDecimal("1")
    end

    # For each bond with rows of this kind (:positions or :trades) whose price
    # was moved off the quoted one: its ticker, its unit and the factors the
    # prices were multiplied by. What a debug entry reports.
    def bond_unit_disagreements(kind)
      rows = kind == :positions ? raw_position_rows.select { |row| row[:side].to_s == "Long" } : raw_trade_rows
      factors = bond_rows(rows).map { |row| [ bond_ticker(row), price_scale(row) ] }
      factors.group_by(&:first).filter_map do |ticker, pairs|
        moved = pairs.map(&:last).reject { |scale| (scale - 1).abs <= BOND_PRICE_TOLERANCE }
        { ticker: ticker, unit_factor: BOND_MULTIPLIER.to_s("F"), differing_rows: moved.size, row_price_factors: moved.uniq.map { |f| f.round(6).to_s("F") } } if moved.any?
      end
    end

    def raw_position_rows
      Array(@ibkr_account.raw_holdings_payload).map(&:with_indifferent_access)
    end

    def raw_trade_rows
      Array((@ibkr_account.raw_activities_payload || {}).with_indifferent_access[:trades]).map(&:with_indifferent_access)
    end

    def bond_rows(rows)
      rows.select { |row| bond?(row) && bond_ticker(row) }
    end

    def asset_category(row)
      row.with_indifferent_access[:asset_category].to_s.strip.upcase
    end

    # The ticker a bond's rows are tracked under, nil when the row lacks the
    # symbol or contract id that names it.
    def bond_ticker(row)
      symbol = row[:symbol].to_s.strip.upcase
      conid = row[:conid].to_s.strip
      "#{BOND_TICKER_PREFIX}#{symbol}:#{conid}" unless symbol.blank? || conid.blank?
    end

    # Securities are global, so an existing row is reused as it stands. The
    # savepoint keeps a lost create race from aborting the import around it.
    def resolve_bond_security(data)
      return nil unless bond_ticker(data)

      ticker = bond_ticker(data)
      Security.find_by(ticker: ticker) || Security.transaction(requires_new: true) do
        Security.create!(
          ticker: ticker,
          name: data[:description].to_s.strip.presence || data[:symbol].to_s.strip.upcase,
          offline: true,
          offline_reason: BOND_OFFLINE_REASON
        )
      end
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      Security.find_by(ticker: ticker)
    end
end
