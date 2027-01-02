require "test_helper"

class CoinstatsEntry::ProcessorTest < ActiveSupport::TestCase
  include GoalPledgeTestHelper

  setup do
    @family = families(:dylan_family)
    @coinstats_item = CoinstatsItem.create!(
      family: @family,
      name: "Test CoinStats Connection",
      api_key: "test_api_key_123"
    )
    @crypto = Crypto.create!
    @account = @family.accounts.create!(
      accountable: @crypto,
      name: "Test Crypto Account",
      balance: 1000,
      currency: "USD"
    )
    @coinstats_account = @coinstats_item.coinstats_accounts.create!(
      name: "Test ETH Wallet",
      currency: "USD",
      current_balance: 5000,
      institution_metadata: { "logo" => "https://example.com/eth.png" }
    )
    AccountProvider.create!(account: @account, provider: @coinstats_account)
  end

  test "names a dust transfer by its real amount" do
    entry = process_wallet_transaction(create_wallet_coin(id: "ethereum", symbol: "ETH"), "Received", items: [ leg("ethereum", "ETH", 0.000000001, 0) ])

    assert_equal "Received 0.000000001 ETH", entry.name
  end

  test "records received coins as a transfer worth what they were that day" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")

    entry = process_wallet_transaction(ether, "Received", items: [ leg("ethereum", "ETH", 1.5, 3000) ])

    assert_equal "coinstats_0xabc", entry.external_id
    assert_equal "Received 1.5 ETH", entry.name
    assert_equal Date.new(2025, 1, 15), entry.date
    assert_equal "USD", entry.currency
    assert_equal 0, entry.amount
    assert_equal BigDecimal("1.5"), entry.trade.qty
    assert_equal 2000, entry.trade.price
    assert_equal "CRYPTO:ETH", entry.trade.security.ticker
    assert_equal "Transfer", entry.trade.investment_activity_label
    assert_equal "Explorer: https://etherscan.io/tx/0xabc", entry.notes
  end

  test "records sent coins together with the network fee" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")

    entry = process_wallet_transaction(ether, "Sent", items: [ leg("ethereum", "ETH", -0.5, 1000) ], fee: leg("ethereum", "ETH", 0.01, 20))

    assert_equal "Sent 0.5 ETH", entry.name
    assert_equal BigDecimal("-0.51"), entry.trade.qty
    assert_equal 2000, entry.trade.price
    assert_equal 0, entry.amount
    assert_includes entry.notes, "Fee: 0.01 ETH"
  end

  test "records each coin's side of a swap in its own account" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    dollar = create_wallet_coin(id: "usd-coin", symbol: "USDC")
    swap = { items: [ leg("ethereum", "ETH", -0.5, 1000), leg("usd-coin", "USDC", 600, 600), leg("usd-coin", "USDC", 400, 400) ] }

    sold = process_wallet_transaction(ether, "Swap", **swap)
    bought = process_wallet_transaction(dollar, "Swap", **swap)

    assert_equal [ "Swap -0.5 ETH", BigDecimal("-0.5"), 2000, 0 ], [ sold.name, sold.trade.qty, sold.trade.price, sold.amount ]
    assert_equal [ "Swap 1000 USDC", 1000, 1, 0 ], [ bought.name, bought.trade.qty, bought.trade.price, bought.amount ]
  end

  test "a swap sells one coin and buys the other, where a transfer does neither" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    dollar = create_wallet_coin(id: "usd-coin", symbol: "USDC")
    ether.account.holdings.create!(
      security: Security::Resolver.new("CRYPTO:ETH").resolve, date: Date.new(2025, 1, 14), qty: 2, price: 2000, amount: 4000, currency: "USD", cost_basis: 1500
    )
    items = [ leg("ethereum", "ETH", -0.5, 1000), leg("usd-coin", "USDC", 1000, 1000) ]

    sold = process_wallet_transaction(ether, "Swap", items: items)
    bought = process_wallet_transaction(dollar, "Swap", items: items)

    assert_equal %w[Exchange Exchange], [ sold, bought ].map { |entry| entry.trade.investment_activity_label }
    assert_equal Money.new(250, "USD"), sold.trade.realized_gain_loss.value
    assert_not GoalPledge.deposit_trade?(bought)
    flows = Portfolio::FlowClassifier.new(scope_account_ids: [ ether.account.id, dollar.account.id ])
    assert_equal %i[internal internal], [ sold, bought ].map { |entry| flows.classify(entry) }

    sent = process_wallet_transaction(ether, "Sent", items: [ items.first ], hash_id: "0xsent")
    received = process_wallet_transaction(dollar, "Received", items: [ items.last ], hash_id: "0xreceived")

    assert_equal %w[Transfer Transfer], [ sent, received ].map { |entry| entry.trade.investment_activity_label }
    assert_nil sent.trade.realized_gain_loss
    assert GoalPledge.deposit_trade?(received)
    assert_equal %i[external_outflow external_inflow], [ sent, received ].map { |entry| flows.classify(entry) }
  end

  test "a swap side without a price, or that only paid the fee, stays a transfer" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    dollar = create_wallet_coin(id: "usd-coin", symbol: "USDC")
    swap = { items: [ leg("dai", "DAI", -1000, 1000), leg("usd-coin", "USDC", 1000, 0) ], fee: leg("ethereum", "ETH", 0.01, 20) }

    unpriced = process_wallet_transaction(dollar, "Swap", **swap)
    fee = process_wallet_transaction(ether, "Swap", **swap)

    assert_equal [ 1000, 0, "Transfer" ], [ unpriced.trade.qty, unpriced.trade.price, unpriced.trade.investment_activity_label ]
    assert_equal [ BigDecimal("-0.01"), "Transfer" ], [ fee.trade.qty, fee.trade.investment_activity_label ]
  end

  test "records the network fee of a transaction that moved another coin" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")

    entry = process_wallet_transaction(ether, "Sent", items: [ leg("usd-coin", "USDC", -100, 100) ], fee: leg("ethereum", "ETH", 0.01, 20))

    assert_equal "Fee 0.01 ETH", entry.name
    assert_equal BigDecimal("-0.01"), entry.trade.qty
    assert_equal 2000, entry.trade.price
  end

  test "records only the network fee of a failed transaction" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")

    entry = process_wallet_transaction(ether, "Sent", items: [ leg("ethereum", "ETH", -0.5, 1000) ], fee: leg("ethereum", "ETH", 0.01, 20), status: "failed")

    assert_equal BigDecimal("-0.01"), entry.trade.qty
  end

  test "lists a wallet transaction that moved none of the coin without an amount" do
    dollar = create_wallet_coin(id: "usd-coin", symbol: "USDC")
    namesake = leg("FakeCoinUSDC", "USDC", 5000, 5000)
    spam = leg("usd-coin", "USDC", 5000, 5000).merge(isSpam: true)
    approval = leg("usd-coin", "USDC", nil, nil)

    [ namesake, spam, approval ].each_with_index do |item, index|
      entry = process_wallet_transaction(dollar, "Received", items: [ item ], hash_id: "0x#{index}", coinData: { count: 5000, symbol: "USDC", currentValue: 5000 })

      assert entry.transaction?
      assert_equal 0, entry.amount
    end
  end

  test "leaves the price open when CoinStats had none" do
    token = create_wallet_coin(id: "some-token", symbol: "TKN")

    entry = process_wallet_transaction(token, "Received", items: [ leg("some-token", "TKN", 100, 0) ])

    assert_equal 100, entry.trade.qty
    assert_equal 0, entry.trade.price
  end

  test "records wallet movements under the security the user picked for the coin" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    ether.account.holdings.create!(
      security: securities(:aapl), provider_security: Security.create!(ticker: "CRYPTO:ETH", offline: true), security_locked: true,
      account_provider: ether.account_provider, date: Date.current, qty: 1.5, price: 2000, amount: 3000, currency: "USD"
    )

    entry = process_wallet_transaction(ether, "Received", items: [ leg("ethereum", "ETH", 1.5, 3000) ])

    assert_equal securities(:aapl), entry.trade.security
  end

  test "replaces the cash transaction an earlier version imported for a wallet movement" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    cash = create_cash_entry(ether)

    entry = process_wallet_transaction(ether, "Received", items: [ leg("ethereum", "ETH", 1.5, 3000) ])

    assert_not Entry.exists?(cash.id)
    assert_equal [ entry ], ether.account.entries.to_a
    assert_equal BigDecimal("1.5"), entry.trade.qty
  end

  test "keeps a cash transaction the user has edited" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    cash = create_cash_entry(ether)
    cash.mark_user_modified!

    assert_equal cash, process_wallet_transaction(ether, "Received", items: [ leg("ethereum", "ETH", 1.5, 3000) ])
    assert_equal [ cash ], ether.account.entries.to_a
  end

  test "keeps a cash transaction the user has matched as a transfer" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    cash = create_cash_entry(ether)
    withdrawal = @account.entries.create!(entryable: Transaction.new, name: "Withdrawal", amount: -cash.amount, currency: cash.currency, date: cash.date)
    inflow, outflow = [ cash, withdrawal ].sort_by(&:amount).map(&:transaction)
    transfer = Transfer.create!(inflow_transaction: inflow, outflow_transaction: outflow, status: "pending")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]

    transfer.confirm!
    assert_equal cash, process_wallet_transaction(ether, "Received", items: items)
    assert_equal cash, process_wallet_transaction(ether, "Received", items: items, status: "failed")
    assert_equal [ true, -3000 ], [ Transfer.exists?(transfer.id), cash.reload.amount ]

    transfer.update!(status: "pending")
    assert process_wallet_transaction(ether, "Received", items: items).trade?
  end

  # Attaching a receipt doesn't mark the entry edited, and a trade can't hold one.
  test "keeps a cash transaction that carries a receipt" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    cash = create_cash_entry(ether)
    cash.transaction.attachments.attach(io: StringIO.new("receipt"), filename: "receipt.pdf", content_type: "application/pdf")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]

    assert_equal cash, process_wallet_transaction(ether, "Received", items: items)
    assert cash.reload.transaction.attachments.attached?

    process_wallet_transaction(ether, "Received", items: items, status: "failed")
    assert_equal [ 0, true ], [ cash.reload.amount, cash.transaction.attachments.attached? ]
  end

  # Edits made without the user-modified flag still lock what they changed.
  test "keeps a cash transaction the user has tagged or edited through the API" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]

    tagged = create_cash_entry(ether)
    tagged.transaction.lock_attr!(:tag_ids)
    assert_equal tagged, process_wallet_transaction(ether, "Received", items: items)

    tagged.transaction.unlock_attr!(:tag_ids)
    tagged.update!(notes: "From the old wallet")
    tagged.lock_saved_attributes!
    assert_equal tagged, process_wallet_transaction(ether, "Received", items: items)

    tagged.update!(locked_attributes: {}, reconciled_at: Time.current)
    assert_equal tagged, process_wallet_transaction(ether, "Received", items: items)
  end

  test "keeps a cash transaction with a category the user chose, not one set automatically" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]
    cash = create_cash_entry(ether)

    cash.transaction.update!(category: categories(:income))
    cash.transaction.lock_attr!(:category_id)
    assert_equal cash, process_wallet_transaction(ether, "Received", items: items)

    # The AI locks each category it assigns.
    cash.transaction.update!(category: nil, locked_attributes: {})
    cash.transaction.enrich_attribute(:category_id, categories(:income).id, source: "ai")
    cash.transaction.lock_attr!(:category_id)
    assert process_wallet_transaction(ether, "Received", items: items).trade?
  end

  test "keeps a cash transaction with a merchant the user chose, not one set automatically" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]
    cash = create_cash_entry(ether)

    # As a change made through the API is.
    cash.transaction.update!(merchant: merchants(:netflix))
    cash.transaction.lock_saved_attributes!
    assert_equal cash, process_wallet_transaction(ether, "Received", items: items)

    # The merchant detector locks the merchant it sets and the one the import gave, and
    # filling in a similar transaction's merchant can lock it.
    %w[ai coinstats similar].each do |source|
      DataEnrichment.where(enrichable: cash.transaction).delete_all
      cash.transaction.update!(merchant: nil, locked_attributes: {})
      cash.transaction.enrich_attribute(:merchant_id, merchants(:netflix).id, source: source)
      cash.transaction.lock_attr!(:merchant_id)
      assert_not CoinstatsEntry::Processor.users_entry?(cash.reload), source
    end
    assert process_wallet_transaction(ether, "Received", items: items).trade?
  end

  test "a deposit that paid a goal pledge as a cash transaction can't pay another as a trade" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    cash = create_cash_entry(ether)
    cash.update!(date: Date.current)
    paid = open_transfer_pledge(ether.account, amount: 3000)
    paid.resolve_with!(cash.transaction)
    waiting = open_transfer_pledge(ether.account, amount: 3000)

    entry = process_wallet_transaction(ether, "Received", date: Time.current.iso8601, items: [ leg("ethereum", "ETH", 1.5, 3000) ])

    assert entry.trade?
    assert_equal paid.id, entry.trade.reload.extra.dig("goal", "pledge_id")
    assert_equal %w[matched open], [ paid, waiting ].map { |pledge| pledge.reload.status }
  end

  test "a deposit that paid a goal pledge can't pay another after CoinStats lists it as failed and restores it" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    received = { date: Time.current.iso8601, items: [ leg("ethereum", "ETH", 1.5, 3000) ] }
    trade = process_wallet_transaction(ether, "Received", **received).trade
    paid = open_transfer_pledge(ether.account, amount: 3000)
    paid.resolve_with_trade!(trade)
    waiting = open_transfer_pledge(ether.account, amount: 3000)

    2.times do
      listing = process_wallet_transaction(ether, "Received", **received, status: "failed")
      assert_equal paid.id, listing.transaction.reload.extra.dig("goal", "pledge_id")
    end

    restored = process_wallet_transaction(ether, "Received", **received)

    assert_equal paid.id, restored.trade.reload.extra.dig("goal", "pledge_id")
    assert_equal %w[matched open], [ paid, waiting ].map { |pledge| pledge.reload.status }
  end

  test "only lists a wallet movement that turns out to have failed or to be spam" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]

    [ { items: items, status: "failed" }, { items: [ items.first.merge(isSpam: true) ] } ].each do |corrected|
      assert process_wallet_transaction(ether, "Received", items: items).trade?

      entry = process_wallet_transaction(ether, "Received", **corrected)
      assert entry.entryable.is_a?(Transaction)
      assert_equal 0, entry.amount
      assert_equal [ entry ], ether.account.entries.reload.to_a
    end
  end

  test "keeps a wallet movement that can't be listed instead" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]
    movement = process_wallet_transaction(ether, "Received", items: items)
    Account::ProviderImportAdapter.any_instance.stubs(:import_transaction).raises(ActiveRecord::RecordNotSaved.new("failed"))

    assert_raises(StandardError) { process_wallet_transaction(ether, "Received", items: items, status: "failed") }
    assert Entry.exists?(movement.id)
  end

  test "keeps a wallet movement edited through the API or reconciled when CoinStats lists it as failed" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]
    entry = process_wallet_transaction(ether, "Received", items: items)

    entry.lock_attr!(:name)
    assert_equal entry, process_wallet_transaction(ether, "Received", items: items, status: "failed")

    entry.update!(locked_attributes: {}, reconciled_at: Time.current)
    assert_equal entry, process_wallet_transaction(ether, "Received", items: items, status: "failed")
    assert entry.reload.trade?
  end

  test "leaves a wallet movement the user has edited alone" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    entry = process_wallet_transaction(ether, "Received", items: [ leg("ethereum", "ETH", 1.5, 3000) ])
    entry.update!(name: "Gift from Ann")
    entry.mark_user_modified!

    assert_equal entry, process_wallet_transaction(ether, "Received", items: [ leg("ethereum", "ETH", 2, 4000) ])
    assert_equal [ "Gift from Ann", BigDecimal("1.5") ], [ entry.reload.name, entry.trade.reload.qty ]
  end

  test "leaves the user's notes on a wallet movement alone" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")
    items = [ leg("ethereum", "ETH", 1.5, 3000) ]
    entry = process_wallet_transaction(ether, "Received", items: items)

    entry.update!(notes: "Gift")
    assert_equal "Gift", process_wallet_transaction(ether, "Received", items: items).notes

    entry.update!(notes: nil)
    entry.mark_user_modified!
    assert_nil process_wallet_transaction(ether, "Received", items: items).reload.notes
  end

  test "stores extra metadata" do
    transaction_data = {
      type: "Received",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 1.0, symbol: "ETH", currentValue: 2000 },
      hash: { id: "0xmeta123", explorerUrl: "https://etherscan.io/tx/0xmeta123" },
      profitLoss: { profit: 100.50, profitPercent: 5.25 },
      fee: { count: 0.001, coin: { symbol: "ETH" }, totalWorth: 2.0 }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)
    processor.process

    entry = @account.entries.last
    extra = entry.transaction.extra["coinstats"]

    assert_equal "0xmeta123", extra["transaction_hash"]
    assert_equal "https://etherscan.io/tx/0xmeta123", extra["explorer_url"]
    assert_equal "Received", extra["transaction_type"]
    assert_equal "ETH", extra["symbol"]
    assert_equal 1.0, extra["count"]
    assert_equal 100.50, extra["profit"]
    assert_equal 5.25, extra["profit_percent"]
    assert_equal 0.001, extra["fee_amount"]
    assert_equal "ETH", extra["fee_symbol"]
    assert_equal 2.0, extra["fee_usd"]
  end

  test "handles UTXO transaction ID format" do
    transaction_data = {
      type: "Received",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 0.1, symbol: "BTC", currentValue: 4000 },
      transactions: [
        { items: [ { id: "utxo_tx_id_123" } ] }
      ]
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)
    processor.process

    entry = @account.entries.last
    assert_equal "coinstats_utxo_tx_id_123", entry.external_id
  end

  test "generates fallback ID when no hash available" do
    transaction_data = {
      type: "Swap",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 100, symbol: "USDC", currentValue: 100 }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)
    processor.process

    entry = @account.entries.last
    # Fallback IDs use a hash digest format: "coinstats_fallback_<16-char-hex>"
    assert_match(/^coinstats_fallback_[a-f0-9]{16}$/, entry.external_id)
  end

  test "raises error when transaction missing identifier" do
    transaction_data = {
      type: nil,
      date: nil,
      coinData: { count: nil }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)

    assert_raises(ArgumentError) do
      processor.process
    end
  end

  test "skips processing when no linked account" do
    unlinked_account = @coinstats_item.coinstats_accounts.create!(
      name: "Unlinked",
      currency: "USD"
    )

    transaction_data = {
      type: "Received",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 1.0, symbol: "ETH", currentValue: 2000 },
      hash: { id: "0xskip123" }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: unlinked_account)

    assert_no_difference "Entry.count" do
      result = processor.process
      assert_nil result
    end
  end

  test "creates notes with transaction details" do
    transaction_data = {
      type: "Received",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 1.5, symbol: "ETH", currentValue: 3000 },
      hash: { id: "0xnotes123", explorerUrl: "https://etherscan.io/tx/0xnotes123" },
      profitLoss: { profit: 150.00, profitPercent: 10.0 },
      fee: { count: 0.002, coin: { symbol: "ETH" }, totalWorth: 4.0 }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)
    processor.process

    entry = @account.entries.last
    assert_includes entry.notes, "1.5 ETH"
    assert_includes entry.notes, "Fee: 0.002 ETH"
    assert_includes entry.notes, "P/L: $150.0 (10.0%)"
    assert_includes entry.notes, "Explorer: https://etherscan.io/tx/0xnotes123"
  end

  test "handles integer timestamp" do
    timestamp = Time.new(2025, 1, 15, 10, 0, 0).to_i

    transaction_data = {
      type: "Received",
      date: timestamp,
      coinData: { count: 1.0, symbol: "ETH", currentValue: 2000 },
      hash: { id: "0xtimestamp123" }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)
    processor.process

    entry = @account.entries.last
    assert_equal Date.new(2025, 1, 15), entry.date
  end

  test "raises error for missing date" do
    transaction_data = {
      type: "Received",
      coinData: { count: 1.0, symbol: "ETH", currentValue: 2000 },
      hash: { id: "0xnodate123" }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)

    assert_raises(ArgumentError) do
      processor.process
    end
  end

  test "builds name with symbol preferring it over coin name" do
    transaction_data = {
      type: "Received",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 1.0, symbol: "WETH" },
      hash: { id: "0xname123" },
      profitLoss: { currentValue: 2000 },
      transactions: [
        { items: [ { coin: { name: "Wrapped Ether" } } ] }
      ]
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)
    processor.process

    entry = @account.entries.last
    assert_equal "Received WETH", entry.name
  end

  test "takes the direction from the type when a wallet transaction lists no items" do
    ether = create_wallet_coin(id: "ethereum", symbol: "ETH")

    transaction_data = {
      type: "swap_out",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 1.0, symbol: "ETH", currentValue: 2000 },
      hash: { id: "0xswap123" }
    }

    entry = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: ether).process

    assert_equal(-1, entry.trade.qty)
    assert_equal 0, entry.trade.price # Its value is today's, not that day's
  end

  test "is idempotent - does not duplicate transactions" do
    transaction_data = {
      type: "Received",
      date: "2025-01-15T10:00:00.000Z",
      coinData: { count: 1.0, symbol: "ETH", currentValue: 2000 },
      hash: { id: "0xidempotent123" }
    }

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: @coinstats_account)

    assert_difference "Entry.count", 1 do
      processor.process
    end

    # Processing again should not create duplicate
    assert_no_difference "Entry.count" do
      processor.process
    end
  end

  test "restores legacy transaction entry if trade import fails" do
    exchange_crypto = Crypto.create!
    exchange_account_record = @family.accounts.create!(
      accountable: exchange_crypto,
      name: "Bitvavo",
      balance: 1000,
      currency: "USD"
    )
    exchange_account = @coinstats_item.coinstats_accounts.create!(
      name: "Bitvavo",
      currency: "USD",
      account_id: "exchange_portfolio:portfolio_123",
      raw_payload: {
        source: "exchange",
        portfolio_account: true,
        portfolio_id: "portfolio_123",
        coins: []
      }
    )
    AccountProvider.create!(account: exchange_account_record, provider: exchange_account)

    legacy_entry = exchange_account_record.entries.create!(
      entryable: Transaction.new,
      external_id: "coinstats_trade_legacy",
      source: "coinstats",
      amount: 100,
      currency: "USD",
      date: Date.new(2025, 1, 15),
      name: "Trade BTC"
    )

    transaction_data = {
      type: "Trade",
      date: "2025-01-15T10:00:00.000Z",
      hash: { id: "trade_legacy" },
      transactions: [
        {
          items: [
            { coin: { id: "bitcoin", symbol: "BTC" }, count: "-0.1", totalWorth: "100" },
            { coin: { id: "ethereum", symbol: "ETH" }, count: "1.5", totalWorth: "100" }
          ]
        }
      ]
    }

    Security::Resolver.any_instance.stubs(:resolve).returns(securities(:aapl))
    Account::ProviderImportAdapter.any_instance.expects(:import_trade).raises(StandardError, "boom")

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: exchange_account)

    assert_raises(StandardError) { processor.process }
    assert exchange_account_record.entries.exists?(id: legacy_entry.id)
  end

  test "exchange trades prefer the disposed asset leg" do
    exchange_crypto = Crypto.create!
    exchange_account_record = @family.accounts.create!(
      accountable: exchange_crypto,
      name: "Bitvavo",
      balance: 1000,
      currency: "USD"
    )
    exchange_account = @coinstats_item.coinstats_accounts.create!(
      name: "Bitvavo",
      currency: "USD",
      account_id: "exchange_portfolio:portfolio_123",
      raw_payload: {
        source: "exchange",
        portfolio_account: true,
        portfolio_id: "portfolio_123",
        coins: []
      }
    )
    AccountProvider.create!(account: exchange_account_record, provider: exchange_account)

    transaction_data = {
      type: "Trade",
      date: "2025-01-15T10:00:00.000Z",
      hash: { id: "trade_disposed_asset" },
      transactions: [
        {
          items: [
            { coin: { id: "bitcoin", symbol: "BTC" }, count: "-0.00335845", totalWorth: "100" },
            { coin: { id: "ethereum", symbol: "ETH" }, count: "0.05580825", totalWorth: "100" }
          ]
        }
      ]
    }

    Security::Resolver.any_instance.stubs(:resolve).returns(securities(:aapl))

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: exchange_account)
    processor.process

    entry = exchange_account_record.entries.order(created_at: :desc).first
    assert_equal "Trade BTC", entry.name
    assert_equal "Sell", entry.trade.investment_activity_label
  end

  test "portfolio exchange fallback keeps disposed asset sign when trade import is skipped" do
    exchange_crypto = Crypto.create!
    exchange_account_record = @family.accounts.create!(
      accountable: exchange_crypto,
      name: "Bitvavo",
      balance: 1000,
      currency: "USD"
    )
    exchange_account = @coinstats_item.coinstats_accounts.create!(
      name: "Bitvavo",
      currency: "USD",
      account_id: "exchange_portfolio:portfolio_123",
      raw_payload: {
        source: "exchange",
        portfolio_account: true,
        portfolio_id: "portfolio_123",
        coins: []
      }
    )
    AccountProvider.create!(account: exchange_account_record, provider: exchange_account)

    transaction_data = {
      type: "Trade",
      date: "2025-01-15T10:00:00.000Z",
      hash: { id: "trade_fallback_sign" },
      transactions: [
        {
          items: [
            { coin: { id: "bitcoin", symbol: "BTC" }, count: "-0.00335845", totalWorth: "100" },
            { coin: { id: "ethereum", symbol: "ETH" }, count: "0.05580825", totalWorth: "100" }
          ]
        }
      ]
    }

    Security::Resolver.any_instance.stubs(:resolve).returns(nil)

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: exchange_account)
    processor.process

    entry = exchange_account_record.entries.order(created_at: :desc).first
    assert_equal BigDecimal("100"), entry.amount
    assert_equal "Trade BTC", entry.name
  end

  test "preserves protected legacy transaction when migrating exchange trade" do
    exchange_crypto = Crypto.create!
    exchange_account_record = @family.accounts.create!(
      accountable: exchange_crypto,
      name: "Bitvavo",
      balance: 1000,
      currency: "USD"
    )
    exchange_account = @coinstats_item.coinstats_accounts.create!(
      name: "Bitvavo",
      currency: "USD",
      account_id: "exchange_portfolio:portfolio_123",
      raw_payload: {
        source: "exchange",
        portfolio_account: true,
        portfolio_id: "portfolio_123",
        coins: []
      }
    )
    AccountProvider.create!(account: exchange_account_record, provider: exchange_account)

    legacy_entry = exchange_account_record.entries.create!(
      entryable: Transaction.new,
      external_id: "coinstats_trade_protected",
      source: "coinstats",
      amount: 100,
      currency: "USD",
      date: Date.new(2025, 1, 15),
      name: "Trade BTC"
    )
    legacy_entry.mark_user_modified!

    transaction_data = {
      type: "Trade",
      date: "2025-01-15T10:00:00.000Z",
      hash: { id: "trade_protected" },
      transactions: [
        {
          items: [
            { coin: { id: "bitcoin", symbol: "BTC" }, count: "-0.00335845", totalWorth: "100" },
            { coin: { id: "ethereum", symbol: "ETH" }, count: "0.05580825", totalWorth: "100" }
          ]
        }
      ]
    }

    Security::Resolver.any_instance.stubs(:resolve).returns(securities(:aapl))

    processor = CoinstatsEntry::Processor.new(transaction_data, coinstats_account: exchange_account)

    assert_no_difference("Trade.count") { assert_equal legacy_entry, processor.process }
    assert_equal "Transaction", legacy_entry.reload.entryable_type
  end

  private
    def create_wallet_coin(id:, symbol:)
      account = @family.accounts.create!(accountable: Crypto.create!, name: symbol, balance: 1000, currency: "USD")
      coinstats_account = @coinstats_item.coinstats_accounts.create!(
        name: symbol, currency: "USD", account_id: id,
        raw_payload: { address: "0x123abc", blockchain: "ethereum", coinId: id, symbol: symbol }
      )
      AccountProvider.create!(account: account, provider: coinstats_account)
      coinstats_account
    end

    def create_cash_entry(coinstats_account)
      coinstats_account.account.entries.create!(
        entryable: Transaction.new, external_id: "coinstats_0xabc", source: "coinstats",
        name: "Received ETH", date: Date.new(2025, 1, 15), amount: -3000, currency: "USD"
      )
    end

    def leg(coin_id, symbol, count, total_worth)
      { coin: { id: coin_id, symbol: symbol }, count: count, totalWorth: total_worth }
    end

    def process_wallet_transaction(coinstats_account, type, items:, hash_id: "0xabc", **attributes)
      transaction = {
        type: type,
        date: "2025-01-15T10:00:00.000Z",
        hash: { id: hash_id, explorerUrl: "https://etherscan.io/tx/#{hash_id}" },
        transactions: [ { action: type, items: items } ]
      }.merge(attributes)

      CoinstatsEntry::Processor.new(transaction, coinstats_account: coinstats_account).process
    end
end
