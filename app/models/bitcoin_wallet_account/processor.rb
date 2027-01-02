# frozen_string_literal: true

class BitcoinWalletAccount::Processor
  SOURCE = "bitcoin_wallet"
  CASH_ANCHOR_SOURCE = "bitcoin_wallet_cash_anchor"

  # Bind a publisher to its wallet and existing account without a separate portfolio.
  def initialize(wallet)
    @wallet = wallet
  end

  # Provider I/O happens before taking accounting locks.
  def prepare_prices(include_account: true)
    Account::MarketDataImporter.new(account).import_all if include_account
    if wallet.security.price_data_provider.present? && !wallet.security.prices.exists?(date: Date.current)
      wallet.security.import_provider_prices(start_date: wallet.baseline_at&.to_date || Date.current, end_date: Date.current)
    end
    currencies = wallet.security.prices.where(date: ..Date.current).distinct.pluck(:currency) - [ account.currency ]
    currencies.each do |currency|
      ExchangeRate.import_provider_rates(from: currency, to: account.currency,
        start_date: wallet.baseline_at&.to_date || Date.current, end_date: Date.current)
    end
  rescue StandardError => error
    DebugLogEntry.capture(category: "provider_sync_error", level: "warn",
      message: "Bitcoin valuation data could not be refreshed", source: self.class.name,
      provider_key: "onchain_wallet", family: account.family, account: account,
      account_provider: wallet.account_provider, metadata: { error_class: error.class.name })
  end

  # Use shared quote precedence and stored FX without HTTP inside publication.
  def price_on(date)
    # A single exact-date market quote outranks the journal and holdings.
    quotes = wallet.security.prices.where(date: date).limit(2).pluck(:currency, :price)
    if quotes.one?
      currency, price = quotes.first
      return price if currency == account.currency

      rate = ExchangeRate.find_stored_rate(from: currency, to: account.currency, date: date)
      return rate && price * rate.rate
    end

    Holding::PortfolioCache.new(account, security_ids: [ wallet.security_id ],
      use_holdings: true, carry_forward_prices: true, stored_rates_only: true).get_price(wallet.security_id, date)&.price
  end

  # Publish only BTC. Shared materializers own cash, other assets and history.
  def process(prepare_prices: true, materialize: true, movements_changed: true)
    return unless wallet.account_provider && wallet.baseline_at

    self.prepare_prices if prepare_prices
    price = price_on(Date.current)
    unless price
      wallet.update!(last_error: "MissingPrice")
      DebugLogEntry.capture(category: "provider_sync_error", level: "warn",
        message: "Bitcoin quantity read successfully, but valuation is unavailable", source: self.class.name,
        provider_key: "onchain_wallet", family: wallet.family, account: account, account_provider: wallet.account_provider)
      return
    end

    wallet.with_lock do
      return unless wallet.account_provider && wallet.baseline_at

      account.with_lock do
        date = Date.current
        external_id = "bitcoin_wallet_#{wallet.id}_#{date.iso8601}"
        amount = wallet.quantity * price
        if !movements_changed && !wallet.pending_materialization_start_date &&
            wallet.account_provider.holdings.exists?(external_id: external_id, date: date, currency: account.currency,
              qty: wallet.quantity, price: price, amount: amount)
          entries = movement_entries
          return unless unpublished_movements?(entries)
        end

        establish_cash_baseline if wallet.initial_valuation_pending?
        earliest_movement = materialize_movements(entries || movement_entries)
        wallet.record_reconciliation!(price: price)
        Account::ProviderImportAdapter.new(account).import_holding(security: wallet.security,
          quantity: wallet.quantity, price: price, amount: amount,
          currency: account.currency, date: date, source: SOURCE,
          external_id: external_id, account_provider_id: wallet.account_provider.id)
        account.holdings.reset
        window = [ wallet.pending_materialization_start_date, earliest_movement ].compact.min
        wallet.update!(last_error: nil, pending_materialization_start_date: window)
        wallet.materialize_balances!(window_start_date: window) if materialize
        window
      end
    end
  end

  private
    attr_reader :wallet

    # Use the existing account as the tenancy and accounting boundary.
    def account
      wallet.account
    end

    def establish_cash_baseline
      account.holdings.where(security: wallet.security, date: ..Date.current).order(date: :desc).first&.reconcile_trade_quantity!
      account.create_cash_anchor!(cash: (0 if account.typed_balance_only?)).update!(source: CASH_ANCHOR_SOURCE)
    end

    def movement_external_id(txid, reversal)
      "bitcoin_wallet_#{wallet.id}_#{txid}#{'_reversal' if reversal}"
    end

    def movement_entries
      account.entries.where(source: SOURCE).includes(:entryable).index_by(&:external_id)
    end

    # A movement can have an entry that still reflects an older wallet read.
    def unpublished_movements?(entries)
      wallet.bitcoin_wallet_transactions.where("present <> baseline").any? do |row|
        entry = entries[movement_external_id(row.txid, row.baseline?)]
        next true unless entry
        next false if entry.protected_from_sync?

        !movement_matches?(entry, **movement_attributes(row))
      end
    end

    def movement_attributes(row)
      {
        quantity: row.baseline? ? -row.quantity : row.quantity,
        date: (row.baseline? ? row.removed_at : row.occurred_at).to_date,
        extra: { "bitcoin_wallet" => { "pending" => !row.confirmed?, "txid" => row.txid },
                 "balance_adjustment" => row.baseline? }
      }
    end

    def movement_matches?(entry, date:, quantity:, extra:)
      entry.date == date && entry.entryable.qty == quantity && entry.entryable.extra.slice(*extra.keys) == extra
    end

    # Reconcile source-scoped transfers and reversals, returning the earliest changed date.
    def materialize_movements(entries)
      window = Date.current
      prices = Holding::PortfolioCache.new(account, security_ids: [ wallet.security_id ], use_holdings: true,
        carry_forward_prices: true, stored_rates_only: true)
      prices_by_date = {}
      wallet.bitcoin_wallet_transactions.find_each do |row|
        external_id = movement_external_id(row.txid, row.baseline?)
        entry = entries[external_id]
        if (row.present? && row.baseline?) || (!row.present? && !row.baseline?)
          if entry && !entry.protected_from_sync?
            window = [ window, entry.date ].min
            entry.entryable.provider_importing = true
            entry.destroy!
          end
          next
        end
        next if entry&.protected_from_sync?

        attributes = movement_attributes(row)
        date = attributes.fetch(:date)
        quantity = attributes.fetch(:quantity)
        price = prices_by_date.fetch(date) { prices_by_date[date] = prices.get_price(wallet.security_id, date)&.price }
        next unless price
        next if entry && movement_matches?(entry, **attributes) && entry.entryable.price == price

        window = [ window, date, entry&.date ].compact.min
        Account::ProviderImportAdapter.new(account).import_trade(
          security: wallet.security, price: price, amount: 0, currency: account.currency,
          external_id: external_id, source: SOURCE,
          name: I18n.t("bitcoin_wallet.movements.#{quantity.positive? ? 'received' : 'sent'}",
            locale: account.family.locale, quantity: quantity.abs.to_s("F")), activity_label: Trade::TRANSFER_LABEL,
          **attributes)
      end
      window
    end
end
