# Imports wallet data from CoinStats API for linked accounts.
# Fetches balances and transactions, then updates local records.
class CoinstatsItem::Importer
  include CoinstatsTransactionIdentifiable

  FETCH_FAILED = Object.new.freeze
  DEFI_UNSUPPORTED_BLOCKCHAINS = %w[
    bitcoin btc litecoin ltc dogecoin doge ripple xrp stellar xlm
    cardano ada polkadot dot cosmos atom
  ].freeze
  # Seconds to wait before each check on a requested transaction sync, about a minute in all.
  TRANSACTION_SYNC_POLL_DELAYS = [ 2, 4, 8, 16, 30 ].freeze

  attr_reader :coinstats_item, :coinstats_provider

  # @param coinstats_item [CoinstatsItem] Item containing accounts to import
  # @param coinstats_provider [Provider::Coinstats] API client instance
  def initialize(coinstats_item, coinstats_provider:)
    @coinstats_item = coinstats_item
    @coinstats_provider = coinstats_provider
  end

  # Imports balance and transaction data for all linked accounts.
  # @return [Hash] Result with :success, :accounts_updated, :transactions_imported
  def import
    Rails.logger.info "CoinstatsItem::Importer - Starting import for item #{coinstats_item.id}"
    @started_at = Time.current

    # CoinStats works differently from bank providers - wallets are added manually
    # via the setup_accounts flow. During sync, we just update existing linked accounts.
    sync_exchange_accounts!

    # Get all linked coinstats accounts (ones with account_provider associations)
    # Disabled (or pending deletion) accounts are skipped: they are hidden from the
    # balance sheet, so fetching them only burns CoinStats credits.
    linked_accounts = coinstats_item.coinstats_accounts
                                    .joins(:account_provider)
                                    .joins(:account).merge(Account.visible)
                                    .includes(:account)
                                    .order(:created_at, :id)

    if linked_accounts.empty?
      Rails.logger.info "CoinstatsItem::Importer - No linked accounts to sync for item #{coinstats_item.id}"
      return { success: true, accounts_updated: 0, transactions_imported: 0 }
    end

    accounts_updated = 0
    accounts_failed = 0
    transactions_imported = 0

    wallet_accounts = linked_accounts.select(&:wallet_source?)
    exchange_accounts = linked_accounts.select(&:exchange_source?)

    failed_defi_wallet_keys = sync_defi_for_wallets!(wallet_accounts)
    defi_sync_failed = fetch_failed?(failed_defi_wallet_keys)
    # When wallet discovery itself failed, the affected wallets are unknown:
    # count the DeFi refresh as a single failure.
    accounts_failed += defi_sync_failed ? 1 : failed_defi_wallet_keys.size

    bulk_balance_data = fetch_balances_for_accounts(wallet_accounts)

    if fetch_failed?(bulk_balance_data)
      accounts_failed += wallet_accounts.size
      Rails.logger.warn "CoinstatsItem::Importer - Wallet bulk fetch failed; preserving existing wallet snapshots for item #{coinstats_item.id}"

      return {
        success: false,
        accounts_updated: 0,
        accounts_failed: accounts_failed,
        transactions_imported: 0,
        wallet_fetch_failed: true,
        **defi_failure_report(failed_defi_wallet_keys)
      }
    end

    # Balances are already in hand, so a wallet whose transactions fail still gets its balance updated.
    wallet_transactions, failed_transaction_wallet_keys, syncing_wallet_keys = fetch_transactions_for_accounts(wallet_accounts)
    # An average over part of a wallet's history would be wrong, so wait until all of it is in.
    wallet_average_buys = fetch_average_buys_for_accounts(wallet_accounts, wallet_transactions.keys - syncing_wallet_keys)
    portfolio_coins_data = fetch_portfolio_coins_for_exchange(exchange_accounts)
    portfolio_transactions_data = fetch_portfolio_transactions_for_exchange(exchange_accounts)

    linked_accounts.each do |coinstats_account|
      begin
        result =
          if coinstats_account.exchange_source?
            update_exchange_account(
              coinstats_account,
              portfolio_coins_data: portfolio_coins_data,
              portfolio_transactions_data: portfolio_transactions_data
            )
          elsif coinstats_account.defi_source?
            # DeFi/staking accounts are kept up to date by sync_defi_for_wallets! above.
            # Mark as failed if the wallet sync for this account's address didn't succeed.
            raw = coinstats_account.raw_payload.to_h.with_indifferent_access
            wallet_key = "#{raw[:blockchain]}:#{raw[:address]}".downcase
            { success: !defi_sync_failed && !failed_defi_wallet_keys.include?(wallet_key), transactions_count: 0 }
          else
            update_wallet_account(
              coinstats_account,
              bulk_balance_data: bulk_balance_data,
              wallet_transactions: wallet_transactions,
              syncing_wallet_keys: syncing_wallet_keys,
              wallet_average_buys: wallet_average_buys
            )
          end
        accounts_updated += 1 if result[:success]
        transactions_imported += result[:transactions_count] || 0
      rescue => e
        accounts_failed += 1
        Rails.logger.error "CoinstatsItem::Importer - Failed to update account #{coinstats_account.id}: #{e.message}"
        log_debug_event(
          level: "error",
          message: "CoinStats account could not be updated",
          account_provider: coinstats_account.account_provider,
          metadata: {
            coinstats_item_id: coinstats_item.id,
            coinstats_account_id: coinstats_account.id,
            error_class: e.class.name,
            error_message: e.message
          }
        )
      end
    end

    Rails.logger.info "CoinstatsItem::Importer - Updated #{accounts_updated} accounts (#{accounts_failed} failed), #{transactions_imported} transactions"

    {
      success: accounts_failed == 0 && failed_transaction_wallet_keys.empty?,
      accounts_updated: accounts_updated,
      accounts_failed: accounts_failed,
      transactions_imported: transactions_imported,
      transactions_failed_wallets: masked_wallet_keys(failed_transaction_wallet_keys),
      **defi_failure_report(failed_defi_wallet_keys)
    }
  end

  private

    # Coins that arrive once an import has begun may not be in the average buy price it reads.
    def started_at
      @started_at ||= Time.current
    end

    def sync_exchange_accounts!
      return unless coinstats_item.exchange_configured?
      return if coinstats_item.coinstats_accounts.any?(&:exchange_source?)

      exchange_portfolio_configurations.each do |config|
        portfolio_coins = coinstats_provider.list_portfolio_coins(portfolio_id: config[:portfolio_id])
        coinstats_account = exchange_portfolio_account_manager.upsert_account!(
          coins_data: portfolio_coins,
          portfolio_id: config[:portfolio_id],
          connection_id: config[:connection_id],
          exchange_name: config[:exchange_name],
          account_name: config[:exchange_name],
          institution_logo: coinstats_item.raw_institution_payload.to_h.with_indifferent_access[:icon]
        )
        exchange_portfolio_account_manager.ensure_local_account!(coinstats_account)
      end
    rescue => e
      Rails.logger.warn "CoinstatsItem::Importer - Exchange account discovery failed: #{e.message}"
    end

    # Fetch balance data for all linked accounts using the bulk endpoint
    # @param linked_accounts [Array<CoinstatsAccount>] Accounts to fetch balances for
    # @return [Array<Hash>, Object] Bulk balance data, or FETCH_FAILED on error
    def fetch_balances_for_accounts(linked_accounts)
      wallets = unique_wallets(linked_accounts)
      return [] if wallets.empty?

      Rails.logger.info "CoinstatsItem::Importer - Fetching balances for #{wallets.size} wallet(s) via bulk endpoint"
      # Build comma-separated string in format "blockchain:address". Sort for a
      # deterministic batch order so the request is stable regardless of the
      # account query order (otherwise the bulk-endpoint param varies run to run).
      wallets_param = wallets
        .sort_by { |w| "#{w[:blockchain]}:#{w[:address]}".downcase }
        .map { |w| "#{w[:blockchain]}:#{w[:address]}" }
        .join(",")
      response = coinstats_provider.get_wallet_balances(wallets_param)
      response.success? ? response.data : bulk_balance_fetch_failed(wallets, response.error)
    rescue => e
      log_debug_event(
        level: "warn",
        message: "CoinStats bulk balance fetch failed",
        metadata: {
          coinstats_item_id: coinstats_item.id,
          wallets: wallets.map { |wallet| "#{wallet[:blockchain]}:#{wallet[:address]}" },
          error_class: e.class.name,
          error_message: e.message
        }
      )
      nil
    end

    def fetch_portfolio_coins_for_exchange(linked_accounts)
      return {} if linked_accounts.empty? && !coinstats_item.exchange_configured?

      exchange_portfolio_configurations(linked_accounts).each_with_object({}) do |config, results|
        Rails.logger.info "CoinstatsItem::Importer - Fetching portfolio coins for CoinStats exchange #{config[:portfolio_id]}"
        results[config[:portfolio_id]] = coinstats_provider.list_portfolio_coins(portfolio_id: config[:portfolio_id])
      end
    rescue => e
      Rails.logger.warn "CoinstatsItem::Importer - Portfolio coins fetch failed: #{e.message}"
      {}
    end

    # Refreshes and fetches each linked wallet's transactions.
    #
    # CoinStats only returns transactions from a sync it was asked to run, so request one
    # per wallet and read each wallet once it finishes, so a slow or failing one doesn't hold
    # up the others. CoinStats bills per wallet, so one combined request would cost the same.
    # @param linked_accounts [Array<CoinstatsAccount>] Accounts to fetch transactions for
    # @return [Array(Hash, Set, Array)] Transaction responses by wallet key, the keys of wallets
    #   that failed, and the keys of wallets still syncing
    def fetch_transactions_for_accounts(linked_accounts)
      transactions = {}
      failed_wallet_keys = Set.new

      syncing = unique_wallets(linked_accounts).select do |wallet|
        refreshing_transactions(wallet, failed_wallet_keys) do
          response_data!(coinstats_provider.sync_wallet_transactions(address: wallet[:address], connection_id: wallet[:blockchain]))
        end
      end

      TRANSACTION_SYNC_POLL_DELAYS.each do |delay|
        break if syncing.empty?

        sleep(delay)
        syncing = syncing.select do |wallet|
          refreshing_transactions(wallet, failed_wallet_keys) do
            status = wallet_sync_status(wallet)
            transactions[wallet_key(**wallet)] = fetch_wallet_transactions(wallet) if status == "synced"
            status == "syncing"
          end
        end
      end

      # A large wallet can take longer than we wait. Read what is there so far; the next
      # import reads the wallet again.
      syncing.each do |wallet|
        refreshing_transactions(wallet, failed_wallet_keys) do
          transactions[wallet_key(**wallet)] = fetch_wallet_transactions(wallet)
          log_unfinished_refresh(wallet)
        end
      end

      [ transactions, failed_wallet_keys, syncing.map { |wallet| wallet_key(**wallet) } ]
    end

    # Fetches the average price paid for each coin in the given wallets. CoinStats bills this
    # per wallet, so a wallet is read once a day; its accounts keep the last figure in between.
    # @param linked_accounts [Array<CoinstatsAccount>] Accounts to fetch average prices for
    # @param synced_wallet_keys [Array<String>] Keys of the wallets whose transactions are up to date
    # @return [Hash] By wallet key, a hash by coin ID of the average price (by currency code)
    #   and how many of the coins held were bought
    def fetch_average_buys_for_accounts(linked_accounts, synced_wallet_keys)
      due_accounts = linked_accounts.reject(&:average_buy_updated_today?)

      unique_wallets(due_accounts).each_with_object({}) do |wallet, average_buys|
        key = wallet_key(**wallet)
        next unless synced_wallet_keys.include?(key)

        average_buys[key] = fetch_wallet_average_buys(wallet)
      rescue => e
        # Gains are an extra: the balance and transactions of this wallet are still good.
        log_debug_event(
          level: "warn",
          message: "CoinStats wallet average buy prices could not be fetched",
          metadata: {
            coinstats_item_id: coinstats_item.id,
            wallet: masked_wallet_keys([ key ]).first,
            error_class: e.class.name,
            error_message: e.message
          }
        )
      end
    end

    def fetch_wallet_average_buys(wallet)
      data = response_data!(coinstats_provider.get_wallet_profit_loss(address: wallet[:address], connection_id: wallet[:blockchain]))

      Array(data.with_indifferent_access[:result]).to_h do |coin|
        [ coin.dig(:coin, :identifier), held_coins_average_buy(coin) ]
      end
    end

    # averageBuy.unrealized covers the coins still held, which is what a holding's cost basis
    # means; averageBuy.allTime also counts coins that were sold since.
    #
    # Both only cover coins that were bought. What coins sent to the wallet cost is unknown,
    # so a position holding any has no average, as with transfers elsewhere in Sure.
    def held_coins_average_buy(coin)
      average_buy = coin.dig(:averageBuy, :unrealized)
      profit, percent = %i[profit profitPercent].map { |figure| coin.dig(figure, :unrealized, :USD).to_d }
      return if average_buy.blank? || percent.zero? || average_buy[:USD].to_d.zero?

      bought = profit / percent * 100 / average_buy[:USD].to_d
      [ average_buy, bought ] if bought >= coin[:count].to_d * CoinstatsAccount::MIN_BOUGHT_SHARE
    end

    # Runs one step of a wallet's transaction refresh. A failure is recorded and returns
    # nil, so it neither stops the other wallets nor discards fetched balances.
    def refreshing_transactions(wallet, failed_wallet_keys)
      yield
    rescue => e
      key = wallet_key(**wallet)
      failed_wallet_keys << key
      log_debug_event(
        level: "warn",
        message: "CoinStats wallet transactions could not be refreshed",
        metadata: {
          coinstats_item_id: coinstats_item.id,
          wallet: masked_wallet_keys([ key ]).first,
          error_class: e.class.name,
          error_message: e.message
        }
      )
      nil
    end

    def log_unfinished_refresh(wallet)
      log_debug_event(
        level: "warn",
        message: "CoinStats wallet transactions read before their refresh finished",
        metadata: {
          coinstats_item_id: coinstats_item.id,
          wallet: masked_wallet_keys([ wallet_key(**wallet) ]).first
        }
      )
    end

    def wallet_sync_status(wallet)
      data = response_data!(coinstats_provider.get_wallet_sync_status(address: wallet[:address], connection_id: wallet[:blockchain])).with_indifferent_access
      status = data[:status]
      return status if status.in?(%w[syncing synced])

      raise Provider::Coinstats::Error, [ "CoinStats wallet sync status: #{status.inspect}", data[:message].presence ].compact.join(". ")
    end

    # Only this wallet is asked for, so what comes back is its own, however CoinStats names
    # the wallet on it.
    def fetch_wallet_transactions(wallet)
      data = response_data!(coinstats_provider.get_wallet_transactions("#{wallet[:blockchain]}:#{wallet[:address]}"))
      return data unless data.is_a?(Hash)

      data = data.with_indifferent_access
      transactions = Array(data[:result]).map do |transaction|
        transaction.merge(address: wallet[:address], connectionId: wallet[:blockchain])
      end
      data.merge(result: transactions)
    end

    def response_data!(response)
      raise response.error unless response.success?

      response.data
    end

    # @return [Array<Hash>] The distinct wallets, as { address:, blockchain: }, behind the given accounts
    def unique_wallets(linked_accounts)
      linked_accounts.filter_map do |account|
        raw = account.raw_payload.to_h.with_indifferent_access
        next unless raw[:address].present? && raw[:blockchain].present?

        { address: raw[:address], blockchain: raw[:blockchain] }
      end.uniq { |wallet| wallet_key(**wallet) }
    end

    def wallet_key(address:, blockchain:)
      "#{blockchain}:#{address}".downcase
    end

    # Records a failed wallet bulk request (e.g. 406 credits limit) in the debug
    # log; the caller then preserves every existing wallet snapshot.
    def bulk_balance_fetch_failed(wallets, error)
      Rails.logger.warn "CoinstatsItem::Importer - Bulk balance fetch failed: #{error&.message}"
      log_debug_event(
        level: "warn",
        message: "CoinStats bulk balance fetch failed; existing wallet snapshots preserved",
        metadata: {
          coinstats_item_id: coinstats_item.id,
          wallets: masked_wallet_keys(Array(wallets).map { |wallet| "#{wallet[:blockchain]}:#{wallet[:address]}" }),
          error_class: error&.class&.name,
          error_message: error&.message
        }
      )
      FETCH_FAILED
    end

    def fetch_portfolio_transactions_for_exchange(linked_accounts)
      return {} if linked_accounts.empty? && !coinstats_item.exchange_configured?

      from = coinstats_item.sync_start_date&.iso8601

      exchange_portfolio_configurations(linked_accounts).each_with_object({}) do |config, results|
        Rails.logger.info "CoinstatsItem::Importer - Fetching exchange transactions for CoinStats exchange #{config[:portfolio_id]} in #{family_currency}"

        begin
          coinstats_provider.sync_exchange(portfolio_id: config[:portfolio_id])

          results[config[:portfolio_id]] = coinstats_provider.list_exchange_transactions(
            portfolio_id: config[:portfolio_id],
            currency: family_currency,
            from: from
          )
        rescue => e
          Rails.logger.warn "CoinstatsItem::Importer - Exchange transactions fetch failed for #{config[:portfolio_id]}: #{e.message}; falling back to portfolio transactions"

          begin
            coinstats_provider.sync_portfolio(portfolio_id: config[:portfolio_id])
            results[config[:portfolio_id]] = coinstats_provider.list_portfolio_transactions(
              portfolio_id: config[:portfolio_id],
              currency: family_currency,
              from: from
            )
          rescue => fallback_error
            Rails.logger.warn "CoinstatsItem::Importer - Portfolio transaction fallback failed for #{config[:portfolio_id]}: #{fallback_error.message}"
            results[config[:portfolio_id]] = []
          end
        end
      end
    rescue => e
      Rails.logger.warn "CoinstatsItem::Importer - Exchange transactions fetch failed: #{e.message}"
      {}
    end

    # Updates a single account with balance and transaction data.
    # @param coinstats_account [CoinstatsAccount] Account to update
    # @param bulk_balance_data [Array, nil] Pre-fetched balance data
    # @param wallet_transactions [Hash] Pre-fetched transaction data by wallet key
    # @param syncing_wallet_keys [Array<String>] Keys of the wallets whose refresh hadn't
    #   finished when their transactions were read
    # @param wallet_average_buys [Hash] Pre-fetched average buy prices by wallet key
    # @return [Hash] Result with :success and :transactions_count
    def update_wallet_account(coinstats_account, bulk_balance_data:, wallet_transactions:, syncing_wallet_keys:, wallet_average_buys:)
      # Get the wallet address and blockchain from the raw payload
      raw = coinstats_account.raw_payload || {}
      address = raw["address"] || raw[:address]
      blockchain = raw["blockchain"] || raw[:blockchain]

      unless address.present? && blockchain.present?
        Rails.logger.warn "CoinstatsItem::Importer - Missing address or blockchain for account #{coinstats_account.id}. Address: #{address.inspect}, Blockchain: #{blockchain.inspect}"
        return { success: false, error: "Missing address or blockchain" }
      end

      if bulk_balance_data.nil?
        log_debug_event(
          level: "warn",
          message: "CoinStats wallet balance sync preserved existing snapshot after bulk fetch failure",
          account_provider: coinstats_account.account_provider,
          metadata: {
            coinstats_item_id: coinstats_item.id,
            coinstats_account_id: coinstats_account.id,
            wallet_address: address,
            blockchain: blockchain,
            reason: "bulk_balance_data_missing"
          }
        )
      elsif wallet_missing_from_bulk_balance_data?(bulk_balance_data, address, blockchain)
        log_debug_event(
          level: "warn",
          message: "CoinStats wallet balance sync preserved existing snapshot because wallet was missing from bulk response",
          account_provider: coinstats_account.account_provider,
          metadata: {
            coinstats_item_id: coinstats_item.id,
            coinstats_account_id: coinstats_account.id,
            wallet_address: address,
            blockchain: blockchain,
            reason: "wallet_missing_from_bulk_response"
          }
        )
      else
        balance_data = coinstats_provider.extract_wallet_balance(bulk_balance_data, address, blockchain)

        # Update the coinstats account with new balance data
        coinstats_account.upsert_coinstats_snapshot!(normalize_balance_data(balance_data, coinstats_account))
      end

      key = wallet_key(address: address, blockchain: blockchain)
      average_buys = wallet_average_buys[key]
      if average_buys
        average_buy, bought = average_buys[coinstats_account.account_id]
        coinstats_account.update_average_buy!(average_buy, bought_quantity: bought, read_at: started_at)
      end

      transactions_count = fetch_and_merge_transactions(
        coinstats_account, address, blockchain, wallet_transactions[key], complete: syncing_wallet_keys.exclude?(key)
      )

      { success: true, transactions_count: transactions_count }
    end

    def wallet_missing_from_bulk_balance_data?(bulk_balance_data, address, blockchain)
      return true unless bulk_balance_data.is_a?(Array)

      bulk_balance_data.none? do |entry|
        entry = entry.with_indifferent_access
        entry[:address]&.downcase == address&.downcase &&
          (entry[:connectionId]&.downcase == blockchain&.downcase ||
           entry[:blockchain]&.downcase == blockchain&.downcase)
      end
    end

    def log_debug_event(level:, message:, metadata:, account_provider: nil)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: "coinstats",
        family: coinstats_item.family,
        account_provider: account_provider,
        metadata: metadata
      )
    end

    def update_exchange_account(coinstats_account, portfolio_coins_data:, portfolio_transactions_data:)
      portfolio_id = exchange_portfolio_id_for(coinstats_account)
      balance_data = portfolio_coins_data[portfolio_id]

      if coinstats_account.exchange_portfolio_account?
        if !balance_data.nil?
          coinstats_account.upsert_coinstats_snapshot!(
            normalize_exchange_portfolio_data(balance_data, coinstats_account, portfolio_id: portfolio_id)
          )
        else
          Rails.logger.warn "CoinstatsItem::Importer - Missing exchange portfolio coin data for account #{coinstats_account.id} (portfolio #{portfolio_id}); preserving previous snapshot"
        end
      else
        matching_coin = find_matching_portfolio_coin(balance_data, coinstats_account)

        if matching_coin.present?
          coinstats_account.upsert_coinstats_snapshot!(
            normalize_portfolio_coin_data(matching_coin, coinstats_account, portfolio_id: portfolio_id)
          )
        else
          Rails.logger.warn "CoinstatsItem::Importer - No matching exchange coin found for account #{coinstats_account.id} (#{coinstats_account.account_id}) in portfolio #{portfolio_id}; preserving previous snapshot"
        end
      end

      transactions_count = fetch_and_merge_portfolio_transactions(coinstats_account, portfolio_transactions_data[portfolio_id])

      { success: true, transactions_count: transactions_count }
    end

    # Brings an account's stored transactions in line with what was read for its wallet:
    # the ones that involve its coin are added or replaced, and the ones that turn out not
    # to be its own are dropped along with their entries.
    # @param coinstats_account [CoinstatsAccount] Account to update
    # @param address [String] Wallet address
    # @param blockchain [String] Blockchain identifier
    # @param wallet_transactions_data [Hash, Array, nil] Pre-fetched transaction data for this wallet
    # @param complete [Boolean] Whether the wallet's refresh had finished when it was read
    # @return [Integer] Number of relevant transactions found
    def fetch_and_merge_transactions(coinstats_account, address, blockchain, wallet_transactions_data, complete: true)
      new_transactions = []
      if wallet_transactions_data.present?
        transactions_data = coinstats_provider.extract_wallet_transactions(wallet_transactions_data, address, blockchain)
        new_transactions = transactions_data.is_a?(Array) ? transactions_data : (transactions_data[:result] || [])
      end

      # Filter transactions to only include those relevant to this coin/token
      coin_id = coinstats_account.account_id
      relevant_transactions = filter_transactions_by_coin(new_transactions, coin_id)
      if coin_id.present?
        relevant_transactions |= new_transactions.select { |tx| tx.with_indifferent_access.dig(:fee, :coin, :id).to_s.casecmp?(coin_id.to_s) }
      end

      others, own = coinstats_account.raw_transactions_payload.to_a.partition { |tx| other_wallets_transaction?(tx, address, blockchain) }
      # A fetched transaction replaces the stored one, as CoinStats may have corrected it since.
      others, own, fetched = [ others, own, relevant_transactions ].map do |transactions|
        transactions.index_by { |tx| extract_coinstats_transaction_id(tx) }.except(nil)
      end
      # Corrected, a transaction may no longer involve this coin.
      listed_ids = new_transactions.map { |tx| extract_coinstats_transaction_id(tx) }
      corrected_away = own.keys & (listed_ids - fetched.keys)
      # Only a finished refresh lists the wallet's latest transactions in full, and a list
      # with none is an answer too. Until one is read, a stored transaction missing from the
      # list is not taken for another wallet's. Nor is one the list says nothing of.
      undecided = others.except(*fetched.keys)
      if complete && wallet_transactions_data.present?
        undecided = unreached(undecided.except(*listed_ids), new_transactions, address, blockchain)
      end

      transactions = own.except(*corrected_away).merge(fetched)
      unnamed = transactions.values.any? { |tx| other_wallets_name?(tx, address, blockchain) }
      return 0 if fetched.empty? && corrected_away.empty? && undecided.size == others.size && !unnamed

      # Together, so that a transaction stays listed, to be removed next time, if removing
      # its entry fails.
      CoinstatsAccount.transaction do
        coinstats_account.upsert_coinstats_transactions_snapshot!(undecided.values + named_for_wallet(transactions.values, address, blockchain))
        remove_imported_entries(coinstats_account, (others.keys | corrected_away) - transactions.keys - undecided.keys)
      end

      relevant_transactions.count
    end

    # A wallet's own transactions carry its name, so they stay its own once another wallet
    # is linked.
    def named_for_wallet(transactions, address, blockchain)
      transactions.map { |transaction| transaction.with_indifferent_access.merge(address: address, connectionId: blockchain) }
    end

    def other_wallets_name?(transaction, address, blockchain)
      transaction = transaction.with_indifferent_access
      wallet_key(address: transaction[:address], blockchain: transaction[:connectionId]) != wallet_key(address: address, blockchain: blockchain)
    end

    # The stored transactions the list read for a wallet says nothing of, among those that may
    # be the wallet's. The list holds the latest transactions up to a limit: one short of it
    # holds them all, and one that reaches it those made after its oldest. One that leaves
    # out a transaction it should hold, known to be the wallet's, may leave out others too.
    # @param stored [Hash] Stored transactions by ID, none of them listed
    # @param listed [Array<Hash>] The transactions read for the wallet
    # @return [Hash] The ones among stored that the list doesn't tell to be another wallet's
    def unreached(stored, listed, address, blockchain)
      own_key = wallet_key(address: address, blockchain: blockchain)
      stored = stored.select { |_id, transaction| possible_wallets(transaction).include?(own_key) }

      full = listed.size >= Provider::Coinstats::WALLET_TRANSACTIONS_LIMIT
      listed_since = listed.filter_map { |transaction| CoinstatsEntry::WalletMovement.time_of(transaction) }.min
      reached = ->(transaction) do
        time = CoinstatsEntry::WalletMovement.time_of(transaction)
        !full || (listed_since.present? && time.present? && time > listed_since)
      end
      listed_ids = listed.map { |transaction| extract_coinstats_transaction_id(transaction) }
      return stored if known_wallet_transactions(address, blockchain).except(*listed_ids).values.any?(&reached)

      stored.reject { |_id, transaction| reached.call(transaction) }
    end

    # The stored transactions known to be a wallet's, of all its coins.
    # @return [Hash] Transactions by ID
    def known_wallet_transactions(address, blockchain)
      key = wallet_key(address: address, blockchain: blockchain)
      @known_wallet_transactions ||= {}
      @known_wallet_transactions[key] ||= coinstats_item.coinstats_accounts
        .select { |account| account.wallet_source? && unique_wallets([ account ]).any? { |wallet| wallet_key(**wallet) == key } }
        .flat_map { |account| account.raw_transactions_payload.to_a }
        .reject { |transaction| other_wallets_transaction?(transaction, address, blockchain) }
        .index_by { |transaction| extract_coinstats_transaction_id(transaction) }.except(nil)
    end

    # A stored transaction is this wallet's if this is the only linked wallet it can be of.
    def other_wallets_transaction?(transaction, address, blockchain)
      possible_wallets(transaction) != [ wallet_key(address: address, blockchain: blockchain) ]
    end

    # One stored without a wallet could be from any of them. One that names its wallet may
    # spell the blockchain another way than the wallet was linked with, so the address
    # decides unless several wallets share it.
    # @return [Array<String>] Keys of the linked wallets a stored transaction can be of
    def possible_wallets(transaction)
      transaction = transaction.with_indifferent_access
      candidates = linked_wallets
      if transaction[:address].present?
        candidates = candidates.select { |wallet| wallet[:address].to_s.casecmp?(transaction[:address].to_s) }
        exact = candidates.select { |wallet| wallet[:blockchain].to_s.casecmp?(transaction[:connectionId].to_s) }
        candidates = exact if exact.any?
      end

      candidates.map { |wallet| wallet_key(**wallet) }
    end

    def linked_wallets
      @linked_wallets ||= unique_wallets(coinstats_item.coinstats_accounts.select(&:wallet_source?))
    end

    # An entry holding a goal pledge claim stays, as the pledge would be left without it.
    def remove_imported_entries(coinstats_account, transaction_ids)
      entries = coinstats_account.current_account.entries.where(source: "coinstats", external_id: transaction_ids.map { |id| "coinstats_#{id}" })
      entries.find_each do |entry|
        next if CoinstatsEntry::Processor.users_entry?(entry) || entry.entryable.extra.to_h.dig("goal", "pledge_id").present?

        entry.destroy!
      end
    end

    def fetch_and_merge_portfolio_transactions(coinstats_account, portfolio_transactions_data)
      return 0 if portfolio_transactions_data.blank?

      relevant_transactions =
        if coinstats_account.exchange_portfolio_account?
          Array(portfolio_transactions_data)
        else
          filter_transactions_by_coin(portfolio_transactions_data, coinstats_account.account_id)
        end
      return 0 if relevant_transactions.empty?

      existing_transactions = coinstats_account.raw_transactions_payload.to_a
      existing_ids = existing_transactions.map { |tx| extract_coinstats_transaction_id(tx) }.compact.to_set

      transactions_to_add = relevant_transactions.select do |tx|
        tx_id = extract_coinstats_transaction_id(tx)
        tx_id.present? && !existing_ids.include?(tx_id)
      end

      if transactions_to_add.any?
        merged_transactions = existing_transactions + transactions_to_add
        coinstats_account.upsert_coinstats_transactions_snapshot!(merged_transactions)
        Rails.logger.info "CoinstatsItem::Importer - Added #{transactions_to_add.count} new exchange transactions for account #{coinstats_account.id}"
      end

      relevant_transactions.count
    end

    # Filter transactions to only include those relevant to a specific coin
    # Transactions can be matched by:
    # - coinData.symbol matching the coin (case-insensitive)
    # - transactions[].items[].coin.id matching the coin_id
    # @param transactions [Array<Hash>] Array of transaction objects
    # @param coin_id [String] The coin ID to filter by (e.g., "chainlink", "ethereum")
    # @return [Array<Hash>] Filtered transactions
    def filter_transactions_by_coin(transactions, coin_id)
      return [] if coin_id.blank?

      coin_id_downcase = coin_id.to_s.downcase

      transactions.select do |tx|
        tx = tx.with_indifferent_access
        coin_identifier = tx.dig(:coinData, :identifier)&.to_s&.downcase

        # Check nested transactions items for coin match
        inner_transactions = tx[:transactions] || []
        matches_nested_item = inner_transactions.any? do |inner_tx|
          inner_tx = inner_tx.with_indifferent_access
          items = inner_tx[:items] || []
          items.any? do |item|
            item = item.with_indifferent_access
            coin = item[:coin]
            next false unless coin.present?

            coin = coin.with_indifferent_access
            coin[:id]&.downcase == coin_id_downcase ||
              coin[:identifier]&.downcase == coin_id_downcase ||
              coin[:symbol]&.downcase == coin_id_downcase
          end
        end

        transfer_transactions = tx[:transfers] || []
        matches_transfer_item = transfer_transactions.any? do |transfer_tx|
          transfer_tx = transfer_tx.with_indifferent_access
          items = transfer_tx[:items] || []
          items.any? do |item|
            item = item.with_indifferent_access
            coin = item[:coin]
            next false unless coin.present?

            coin = coin.with_indifferent_access
            coin[:id]&.downcase == coin_id_downcase ||
              coin[:identifier]&.downcase == coin_id_downcase ||
              coin[:symbol]&.downcase == coin_id_downcase
          end
        end

        coin_identifier == coin_id_downcase || matches_nested_item || matches_transfer_item
      end
    end

    # Normalizes API balance data to a consistent schema for storage.
    # @param balance_data [Array<Hash>] Raw token balances from API
    # @param coinstats_account [CoinstatsAccount] Account for context
    # @return [Hash] Normalized snapshot with id, balance, address, etc.
    def normalize_balance_data(balance_data, coinstats_account)
      # CoinStats get_wallet_balance returns an array of token balances directly
      # Normalize it to match our expected schema
      # Preserve existing address/blockchain from raw_payload
      existing_raw = coinstats_account.raw_payload.to_h.with_indifferent_access

      # Find the matching token for this account to extract id, logo, and balance
      matching_token = find_matching_token(balance_data, coinstats_account)

      source_snapshot = (matching_token || {}).to_h.with_indifferent_access

      {
        # Use existing account_id if set, otherwise extract from matching token
        id: coinstats_account.account_id.presence || matching_token&.dig(:coinId) || matching_token&.dig(:id),
        name: coinstats_account.name,
        balance: coinstats_account.inferred_current_balance(source_snapshot),
        currency: coinstats_account.inferred_currency(source_snapshot),
        address: existing_raw[:address],
        blockchain: existing_raw[:blockchain],
        # Fetched separately, and less often, than balances
        averageBuy: existing_raw[:averageBuy],
        average_buy_read_at: existing_raw[:average_buy_read_at],
        average_buy_quantity: coinstats_account.bought_still_held(existing_raw[:average_buy_quantity], source_snapshot),
        price_history_from: existing_raw[:price_history_from],
        # Extract logo from the matching token
        institution_logo: matching_token&.dig(:imgUrl),
        # Preserve original data
        raw_balance_data: balance_data
      }.merge(source_snapshot.slice(:amount, :count, :price, :priceUsd, :symbol, :coinId, :isFiat, :imgUrl))
    end

    # Finds the token in balance_data that matches this account.
    # Matches by account_id (coinId) first, then falls back to name.
    # @param balance_data [Array<Hash>] Token balances from API
    # @param coinstats_account [CoinstatsAccount] Account to match
    # @return [Hash, nil] Matching token data or nil
    def find_matching_token(balance_data, coinstats_account)
      tokens = normalize_tokens(balance_data).map(&:with_indifferent_access)
      return nil if tokens.empty?

      # First try to match by account_id (coinId) if available
      if coinstats_account.account_id.present?
        account_id = coinstats_account.account_id.to_s
        matching = tokens.find do |token|
          token_id = (token[:coinId] || token[:id])&.to_s
          token_id == account_id
        end
        return matching if matching
      end

      # Fall back to matching by name (handles legacy accounts without account_id)
      account_name = coinstats_account.name&.downcase
      return nil if account_name.blank?

      tokens.find do |token|
        token_name = token[:name]&.to_s&.downcase
        token_symbol = token[:symbol]&.to_s&.downcase

        # Match if account name contains the token name or symbol, or vice versa
        account_name.include?(token_name) || token_name.include?(account_name) ||
          (token_symbol.present? && (account_name.include?(token_symbol) || token_symbol == account_name))
      end
    end

    # Normalizes various response formats to an array of tokens.
    # @param balance_data [Array, Hash, nil] Raw balance response
    # @return [Array<Hash>] Array of token hashes
    def normalize_tokens(balance_data)
      if balance_data.is_a?(Array)
        balance_data
      elsif balance_data.is_a?(Hash)
        balance_data[:result] || balance_data[:tokens] || []
      else
        []
      end
    end

    def fetch_failed?(data)
      data.equal?(FETCH_FAILED)
    end

    def find_matching_portfolio_coin(balance_data, coinstats_account)
      Array(balance_data).map(&:with_indifferent_access).find do |coin_data|
        coin = coin_data[:coin].to_h.with_indifferent_access
        identifier = coin[:identifier].presence || coin_data[:coinId].presence
        symbol = coin[:symbol].presence || coin_data[:symbol].presence
        base_name = coinstats_account.name.to_s.sub(/\s+\([^)]*\)\z/, "").downcase

        identifier.to_s.casecmp?(coinstats_account.account_id.to_s) ||
          symbol.to_s.casecmp?(coinstats_account.account_id.to_s) ||
          symbol.to_s.casecmp?(coinstats_account.asset_symbol.to_s) ||
          coin[:name].to_s.downcase == base_name
      end
    end

    def normalize_portfolio_coin_data(balance_data, coinstats_account, portfolio_id:)
      existing_raw = coinstats_account.raw_payload.to_h.with_indifferent_access
      portfolio_coin = balance_data.to_h.with_indifferent_access
      coin = portfolio_coin[:coin].to_h.with_indifferent_access
      source_snapshot = {
        source: existing_raw[:source] || "exchange",
        portfolio_id: portfolio_id,
        connection_id: existing_raw[:connection_id] || coinstats_item.exchange_connection_id,
        exchange_name: existing_raw[:exchange_name] || exchange_display_name,
        coin: coin
      }.merge(portfolio_coin)

      {
        id: coin[:identifier].presence || coinstats_account.account_id,
        name: coinstats_account.name,
        balance: coinstats_account.inferred_current_balance(source_snapshot),
        currency: coinstats_account.inferred_currency(source_snapshot),
        provider: existing_raw[:exchange_name].presence || exchange_display_name,
        account_status: "active",
        portfolio_id: portfolio_id,
        connection_id: existing_raw[:connection_id] || coinstats_item.exchange_connection_id,
        institution_logo: coin[:icon],
        raw_balance_data: portfolio_coin
      }.merge(existing_raw.slice(:source, :exchange_name))
       .merge(portfolio_coin.slice(:coin, :count, :price, :averageBuy, :averageSell, :profit, :profitPercent, :coinId, :isFiat))
    end

    def normalize_exchange_portfolio_data(balance_data, coinstats_account, portfolio_id:)
      existing_raw = coinstats_account.raw_payload.to_h.with_indifferent_access
      coins = Array(balance_data).map { |coin| coin.with_indifferent_access.to_h }

      snapshot = existing_raw.merge(
        source: "exchange",
        portfolio_account: true,
        portfolio_id: portfolio_id,
        connection_id: existing_raw[:connection_id] || coinstats_item.exchange_connection_id,
        exchange_name: existing_raw[:exchange_name] || exchange_display_name,
        name: coinstats_account.name,
        institution_logo: existing_raw[:institution_logo].presence || coinstats_item.raw_institution_payload.to_h.with_indifferent_access[:icon],
        coins: coins
      )

      {
        id: coinstats_account.account_id.presence || exchange_portfolio_account_manager.portfolio_account_id(portfolio_id),
        name: coinstats_account.name,
        balance: coinstats_account.inferred_current_balance(snapshot),
        currency: coinstats_account.inferred_currency(snapshot),
        provider: snapshot[:exchange_name],
        account_status: "active",
        portfolio_id: portfolio_id,
        connection_id: snapshot[:connection_id],
        institution_logo: snapshot[:institution_logo],
        portfolio_account: true,
        coins: coins
      }.merge(snapshot.slice(:source, :exchange_name))
    end

    def exchange_display_name
      coinstats_item.institution_name.presence || coinstats_item.exchange_connection_id.to_s.titleize
    end

    def exchange_portfolio_account_manager
      @exchange_portfolio_account_manager ||= CoinstatsItem::ExchangePortfolioAccountManager.new(coinstats_item)
    end

    def exchange_portfolio_configurations(linked_accounts = [])
      configurations = []

      if coinstats_item.exchange_configured?
        configurations << {
          portfolio_id: coinstats_item.exchange_portfolio_id,
          connection_id: coinstats_item.exchange_connection_id,
          exchange_name: exchange_display_name
        }
      end

      Array(linked_accounts).select(&:exchange_source?).each do |account|
        raw = account.raw_payload.to_h.with_indifferent_access
        portfolio_id = raw[:portfolio_id].presence || account.wallet_address.presence
        next if portfolio_id.blank?

        configurations << {
          portfolio_id: portfolio_id,
          connection_id: raw[:connection_id].presence || coinstats_item.exchange_connection_id,
          exchange_name: raw[:exchange_name].presence || exchange_display_name
        }
      end

      configurations.uniq { |config| config[:portfolio_id] }
    end

    def exchange_portfolio_id_for(coinstats_account)
      raw = coinstats_account.raw_payload.to_h.with_indifferent_access
      raw[:portfolio_id].presence || coinstats_account.wallet_address.presence || coinstats_item.exchange_portfolio_id
    end

    def family_currency
      coinstats_item.family.currency.presence || "USD"
    end

    # Syncs DeFi/staking positions for all unique wallet addresses by delegating
    # to DefiAccountManager, which owns discovery, upsert, and zero-out logic.
    # Returns a Set of "blockchain:address" keys for wallets that failed to sync,
    # so the caller can accurately mark individual DeFi accounts as failed, or
    # FETCH_FAILED when the wallets to sync could not even be determined.
    def sync_defi_for_wallets!(wallet_accounts)
      # Include existing DeFi accounts as address sources so staking positions stay
      # current even if the parent wallet account has been removed.
      defi_accounts = coinstats_item.coinstats_accounts.joins(:account_provider)
                                    .joins(:account).merge(Account.visible)
                                    .select(&:defi_source?)

      unique_wallets = (wallet_accounts + defi_accounts).uniq(&:id).filter_map do |account|
        raw = account.raw_payload.to_h.with_indifferent_access
        next unless raw[:address].present? && raw[:blockchain].present?
        next unless defi_supported_blockchain?(raw[:blockchain])

        { address: raw[:address], blockchain: raw[:blockchain] }
      end.uniq { |w| [ w[:address].downcase, w[:blockchain].downcase ] }

      return Set.new if unique_wallets.empty?

      manager = CoinstatsItem::DefiAccountManager.new(coinstats_item)
      failed_wallet_keys = Set.new

      unique_wallets.each do |wallet|
        result = manager.sync_wallet!(address: wallet[:address], blockchain: wallet[:blockchain], provider: coinstats_provider)
        next if result

        failed_wallet_keys << "#{wallet[:blockchain]}:#{wallet[:address]}".downcase
        log_debug_event(
          level: "warn",
          message: "CoinStats DeFi positions could not be fully refreshed; some positions may be out of date",
          metadata: {
            coinstats_item_id: coinstats_item.id,
            wallet: masked_wallet_keys([ "#{wallet[:blockchain]}:#{wallet[:address]}" ]).first
          }
        )
      end

      failed_wallet_keys
    rescue => e
      wallet_keys = unique_wallets&.map { |wallet| "#{wallet[:blockchain]}:#{wallet[:address]}".downcase }

      log_debug_event(
        level: "error",
        message: "CoinStats DeFi sync failed unexpectedly",
        metadata: {
          coinstats_item_id: coinstats_item.id,
          stage: wallet_keys.nil? ? "wallet_discovery" : "wallet_sync",
          wallets: wallet_keys && masked_wallet_keys(wallet_keys),
          error_class: e.class.name,
          error_message: e.message
        }
      )

      # Never report an unexpected crash as a successful DeFi refresh: every
      # wallet in scope is failed, and an unknown scope fails the whole refresh.
      wallet_keys.nil? ? FETCH_FAILED : (failed_wallet_keys || Set.new).merge(wallet_keys)
    end

    # When wallet discovery itself failed, the wallets are unknown: the whole
    # DeFi refresh is reported as failed rather than any one wallet.
    def defi_failure_report(failed_defi_wallet_keys)
      if fetch_failed?(failed_defi_wallet_keys)
        { defi_refresh_failed: true, defi_failed_wallets: [] }
      else
        { defi_failed_wallets: masked_wallet_keys(failed_defi_wallet_keys) }
      end
    end

    # "ethereum:0x1234...abcd" - wallet keys are reported to the UI and logs
    # without the full address.
    def masked_wallet_keys(keys)
      Array(keys).map do |key|
        blockchain, address = key.to_s.split(":", 2)
        address = "#{address[0, 6]}...#{address[-4, 4]}" if address.to_s.length > 10
        "#{blockchain}:#{address}"
      end.sort
    end

    def defi_supported_blockchain?(blockchain)
      blockchain.present? && !DEFI_UNSUPPORTED_BLOCKCHAINS.include?(blockchain.to_s.downcase)
    end
end
