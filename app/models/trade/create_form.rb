class Trade::CreateForm
  include ActiveModel::Model

  SECURITY_TRADE_LABELS = {
    "buy" => "Buy",
    "sell" => "Sell",
    "sweep_in" => "Sweep In",
    "sweep_out" => "Sweep Out",
    "reinvestment" => "Reinvestment"
  }.freeze

  CASH_TRADE_LABELS = {
    "dividend" => "Dividend",
    "interest" => "Interest",
    "fee" => "Fee"
  }.freeze

  ACTIVITY_LABELS = SECURITY_TRADE_LABELS.merge(CASH_TRADE_LABELS).freeze
  TRANSFER_TYPES = %w[deposit withdrawal].freeze
  SUPPORTED_TYPES = (ACTIVITY_LABELS.keys + TRANSFER_TYPES).freeze

  attr_accessor :account, :date, :amount, :currency, :qty,
                :price, :fee, :ticker, :manual_ticker, :security_id, :type, :transfer_account_id

  # Either creates a trade, transaction, or transfer based on type
  # Returns the model, regardless of success or failure
  def create
    case type
    when *SECURITY_TRADE_LABELS.keys
      create_trade
    when "dividend"
      create_dividend_income
    when "interest"
      create_interest_income
    when "fee"
      create_fee
    when "deposit", "withdrawal"
      create_transfer
    end
  end

  private
    # Users can either look up a ticker from a provider or enter a manual, "offline" ticker (that we won't fetch prices for)
    def security
      # The sale picker sends the id of a security the account holds or has
      # bought (a purchase dated in the future has no holding yet); only those
      # can be picked this way. The sale limit checks the quantity.
      if security_id.present?
        traded = Trade.joins(:entry).where(entries: { account_id: account.id }).select(:security_id)
        return Security.standard.where(id: account.holdings.select(:security_id))
          .or(Security.standard.where(id: traded)).find_by(id: security_id)
      end

      parsed = ticker.present? ? Security.parse_combobox_id(ticker) : { ticker: manual_ticker }
      return nil if parsed[:ticker].blank?

      Security::Resolver.new(
        parsed[:ticker],
        exchange_operating_mic: parsed[:exchange_operating_mic],
        price_provider: parsed[:price_provider]
      ).resolve
    end

    def ticker_present?
      ticker.present? || manual_ticker.present?
    end

    def create_trade
      return entry_with_error("trades.form.trade_requires_security") unless security_id.present? || ticker_present?

      save_entry do
        sec = security
        next entry_with_error("trades.form.trade_requires_security") unless sec

        signed_qty = sell_side_trade? ? -qty.to_d.abs : qty.to_d.abs
        signed_amount = signed_qty * price.to_d + fee.to_d
        label = SECURITY_TRADE_LABELS.fetch(type)

        account.entries.new(
          name: trade_name(label, signed_qty.abs, sec.ticker),
          date: date,
          amount: signed_amount,
          currency: currency,
          entryable: Trade.new(
            qty: signed_qty,
            price: price,
            fee: fee.to_d,
            currency: currency,
            security: sec,
            investment_activity_label: label
          )
        )
      end
    end

    # Dividends are always a Trade. Security is required.
    def create_dividend_income
      return entry_with_error("trades.form.dividend_requires_security") unless ticker_present?

      entry = save_entry_in_transaction do
        # Only resolution is rescued. The transaction's commit callbacks run
        # after the entry saved below has committed (on the web path) and outside
        # this rescue: when resolution schedules a deferred enqueue (e.g.
        # SecurityPlaceholderSettlementJob for a pending placeholder), a
        # queue failure there must surface as-is instead of being reported
        # as dividend_requires_security for the already-saved entry, which
        # would invite a duplicate on retry.
        sec = begin
          security
        rescue => e
          Rails.logger.warn("Dividend security resolution failed: #{e.class} - #{e.message}")
          nil
        end
        next entry_with_error("trades.form.dividend_requires_security") unless sec

        label = CASH_TRADE_LABELS.fetch("dividend")
        build_income_trade(sec: sec, label: label, name: "#{label}: #{sec.ticker}")
      end

      # Saved-entry steps run outside the rescue above, after the savepoint
      # phase; a caller's transaction (e.g. the API's) may still be open. A
      # failure here must surface as-is, not be swallowed as
      # dividend_requires_security: on the API path it rolls back the outer
      # transaction, and on the web path the entry stays persisted while the
      # failure surfaces — either way it is not misreported as a missing
      # security for a committed entry, which would invite a duplicate on retry.
      run_saved_entry_steps(entry)
      entry
    end

    # Interest in an investment account is always a Trade.
    # Falls back to a synthetic cash security when none is selected.
    def create_interest_income
      save_entry do
        sec = ticker_present? ? security : Security.cash_for(account, currency: currency)
        next entry_with_error("trades.form.security_required") unless sec

        label = CASH_TRADE_LABELS.fetch("interest")
        name = sec.cash? ? label : "#{label}: #{sec.ticker}"
        build_income_trade(sec: sec, label: label, name: name)
      end
    end

    def create_fee
      save_entry do
        sec = ticker_present? ? security : Security.cash_for(account, currency: currency)
        next entry_with_error("trades.form.security_required") unless sec

        label = CASH_TRADE_LABELS.fetch("fee")
        name = sec.cash? ? label : "#{label}: #{sec.ticker}"
        build_income_trade(sec: sec, label: label, name: name, amount_sign: 1)
      end
    end

    def build_income_trade(sec:, label:, name:, amount_sign: -1)
      account.entries.build(
        name: name,
        date: date,
        amount: amount.to_d.abs * amount_sign,
        currency: currency,
        entryable: Trade.new(
          qty: 0,
          price: 0,
          fee: 0,
          currency: currency,
          security: sec,
          investment_activity_label: label
        )
      )
    end

    # Saving is split in two phases: the transaction/savepoint phase (security
    # resolution plus entry save) and the saved-entry steps, which run only on
    # a persisted entry, after that phase — a caller's transaction (e.g. the
    # API's) may still be open — and outside any rescue around the first phase.
    def save_entry(&block)
      entry = save_entry_in_transaction(&block)
      run_saved_entry_steps(entry)
      entry
    end

    # Resolving a security saves it when it is new, so the entry built from it is saved
    # in the same transaction, and an entry that fails to save takes the new security
    # with it. requires_new keeps that true inside a caller's transaction (the API's).
    # The rollback covers the whole resolution step, not only a newly created security:
    # incidental metadata updates resolution makes to an existing security are rolled
    # back too when the entry does not save.
    def save_entry_in_transaction
      entry = nil

      Entry.transaction(requires_new: true) do
        entry = yield
        raise ActiveRecord::Rollback if entry.errors.any?

        saved = SECURITY_TRADE_LABELS.key?(type) ? Trade::SaleLimit.save(entry) : entry.save
        raise ActiveRecord::Rollback unless saved
      end

      entry
    end

    def run_saved_entry_steps(entry)
      return unless entry.persisted?

      entry.lock_saved_attributes!
      account.sync_later
    end

    def entry_with_error(message_key)
      entry = account.entries.build(entryable: Trade.new)
      entry.errors.add(:base, I18n.t(message_key))
      entry
    end

    def sell_side_trade?
      %w[sell sweep_out].include?(type)
    end

    def trade_name(label, quantity, ticker)
      return Trade.build_name(type, quantity, ticker) if %w[buy sell].include?(type)

      "#{label} #{quantity.to_d} shares of #{ticker}"
    end

    def create_transfer
      if transfer_account_id.present?
        from_account_id = type == "withdrawal" ? account.id : transfer_account_id
        to_account_id = type == "withdrawal" ? transfer_account_id : account.id

        Transfer::Creator.new(
          family: account.family,
          source_account_id: from_account_id,
          destination_account_id: to_account_id,
          date: date,
          amount: amount
        ).create
      else
        create_unlinked_transfer
      end
    end

    # If user doesn't provide the reciprocal account, it's a regular transaction
    def create_unlinked_transfer
      signed_amount = type == "deposit" ? amount.to_d * -1 : amount.to_d

      entry = account.entries.build(
        name: signed_amount < 0 ? "Deposit to #{account.name}" : "Withdrawal from #{account.name}",
        date: date,
        amount: signed_amount,
        currency: currency,
        entryable: Transaction.new
      )

      if entry.save
        entry.lock_saved_attributes!
        account.sync_later
        GoalPledge::Reconciler.run_after_commit(entry) if signed_amount.negative?
      end

      entry
    end
end
