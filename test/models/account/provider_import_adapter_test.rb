require "test_helper"

class Account::ProviderImportAdapterTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @adapter = Account::ProviderImportAdapter.new(@account)
    @family = families(:dylan_family)
  end

  test "imports transaction with all parameters" do
    category = categories(:income)
    merchant = ProviderMerchant.create!(
      provider_merchant_id: "test_merchant_123",
      name: "Test Merchant",
      source: "plaid"
    )

    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "plaid_test_123",
        amount: 100.50,
        currency: "USD",
        date: Date.today,
        name: "Test Transaction",
        source: "plaid",
        category_id: category.id,
        merchant: merchant
      )

      assert_equal 100.50, entry.amount
      assert_equal "USD", entry.currency
      assert_equal Date.today, entry.date
      assert_equal "Test Transaction", entry.name
      assert_equal category.id, entry.transaction.category_id
      assert_equal merchant.id, entry.transaction.merchant_id
    end
  end

  test "imports transaction with minimal parameters" do
    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "simplefin_abc",
        amount: 50.00,
        currency: "USD",
        date: Date.today,
        name: "Simple Transaction",
        source: "simplefin"
      )

      assert_equal 50.00, entry.amount
      assert_equal "simplefin_abc", entry.external_id
      assert_equal "simplefin", entry.source
      assert_nil entry.transaction.category_id
      assert_nil entry.transaction.merchant_id
    end
  end

  test "applies an explicit provider kind on a depository account" do
    entry = @adapter.import_transaction(
      external_id: "up_transfer_1",
      amount: -50.00,
      currency: "USD",
      date: Date.today,
      name: "Transfer to Savings",
      source: "up",
      kind: "funds_movement"
    )

    assert_equal "funds_movement", entry.transaction.kind
  end

  test "account-type kind takes precedence over an explicit provider kind" do
    loan_adapter = Account::ProviderImportAdapter.new(accounts(:loan))

    entry = loan_adapter.import_transaction(
      external_id: "up_loan_repayment_1",
      amount: -200.00,
      currency: "USD",
      date: Date.today,
      name: "Home Loan Repayment",
      source: "up",
      kind: "funds_movement"
    )

    assert_equal "loan_payment", entry.transaction.kind,
                 "a repayment on a Loan account must stay loan_payment, not the provider's funds_movement"
  end

  test "re-importing a matched loan payment leg keeps the kinds its transfer set" do
    loan_adapter = Account::ProviderImportAdapter.new(accounts(:loan))

    loan_entry = loan_adapter.import_transaction(
      external_id: "plaid_loan_inflow_1",
      amount: -200.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment Received",
      source: "plaid"
    )
    checking_entry = @adapter.import_transaction(
      external_id: "plaid_checking_outflow_1",
      amount: 200.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment",
      source: "plaid"
    )

    @family.auto_match_transfers!

    transfer = loan_entry.transaction.reload.transfer
    assert transfer.present?, "expected the two legs to be auto-matched"
    transfer.confirm!
    assert_equal "funds_movement", loan_entry.transaction.kind
    assert_equal "loan_payment", checking_entry.transaction.reload.kind

    # The next sync of the loan account sees a negative amount on a Loan and
    # would classify the leg as loan_payment again, which makes budgets and
    # reports count the same repayment as an expense on both legs.
    loan_adapter.import_transaction(
      external_id: "plaid_loan_inflow_1",
      amount: -200.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment Received",
      source: "plaid"
    )

    assert_equal "funds_movement", loan_entry.transaction.reload.kind
    assert_equal "loan_payment", checking_entry.transaction.reload.kind
  end

  test "a broker deposit labelled as a contribution keeps no category once matched as a plain transfer leg" do
    broker = Account::ProviderImportAdapter.new(accounts(:investment))
    deposit = { external_id: "broker_deposit_1", amount: -250.00, currency: "USD", date: Date.current,
                name: "Deposit", source: "plaid", investment_activity_label: "Contribution" }
    broker_entry = broker.import_transaction(**deposit)
    assert_equal @family.investment_contributions_category, broker_entry.transaction.category

    checking_entry = @account.entries.create!(
      name: "To broker", date: Date.current, amount: 250, currency: "USD", entryable: Transaction.new
    )
    transfer = Transfer.create!(inflow_transaction: broker_entry.transaction, outflow_transaction: checking_entry.transaction)
    transfer.confirm!

    assert_equal "funds_movement", broker_entry.transaction.reload.kind
    assert_nil broker_entry.transaction.category

    broker.import_transaction(**deposit)

    assert_equal "funds_movement", broker_entry.transaction.reload.kind
    assert_nil broker_entry.transaction.category
  end

  test "a deposit labelled as a contribution on a bank account stays a standard inflow" do
    entry = @adapter.import_transaction(
      external_id: "snaptrade_chequing_deposit_1",
      amount: -1500.00,
      currency: "USD",
      date: Date.current,
      name: "Payroll deposit",
      source: "snaptrade",
      investment_activity_label: "Contribution"
    )

    assert_equal "standard", entry.transaction.kind
    assert_nil entry.transaction.category
  end

  test "re-importing a contribution the user turned into a plain transfer keeps that choice" do
    checking_entry = @adapter.import_transaction(
      external_id: "plaid_checking_to_broker",
      amount: 300.00,
      currency: "USD",
      date: Date.current,
      name: "To broker",
      source: "plaid"
    )
    broker_entry = accounts(:investment).entries.create!(
      name: "From checking", date: Date.current, amount: -300, currency: "USD", entryable: Transaction.new
    )
    transfer = Transfer.create!(inflow_transaction: broker_entry.transaction, outflow_transaction: checking_entry.transaction)
    transfer.confirm!
    transfer.update_investment_contribution!(false)

    # A provider kind hint makes the adapter re-derive the leg from its transfer.
    @adapter.import_transaction(
      external_id: "plaid_checking_to_broker",
      amount: 300.00,
      currency: "USD",
      date: Date.current,
      name: "To broker",
      source: "plaid",
      kind: "standard"
    )

    assert_equal "funds_movement", checking_entry.transaction.reload.kind
  end

  test "re-importing an unconfirmed auto-matched leg does not give it a transfer kind" do
    loan_entry = Account::ProviderImportAdapter.new(accounts(:loan)).import_transaction(
      external_id: "plaid_loan_inflow_pending", amount: -200.00, currency: "USD",
      date: Date.current, name: "Loan Repayment Received", source: "plaid"
    )
    checking_entry = @adapter.import_transaction(
      external_id: "plaid_checking_outflow_pending", amount: 200.00, currency: "USD",
      date: Date.current, name: "Loan Repayment", source: "plaid"
    )

    @family.auto_match_transfers!
    transfer = checking_entry.transaction.reload.transfer
    assert transfer.present?, "expected the two legs to be auto-matched"
    assert transfer.pending?

    @adapter.import_transaction(
      external_id: "plaid_checking_outflow_pending", amount: 200.00, currency: "USD",
      date: Date.current, name: "Loan Repayment", source: "plaid", kind: "funds_movement"
    )

    assert_equal "funds_movement", checking_entry.transaction.reload.kind
    assert_not_equal "loan_payment", checking_entry.transaction.kind
  end

  test "a provider transfer hint does not overwrite the kind of a matched payment leg" do
    loan_entry = Account::ProviderImportAdapter.new(accounts(:loan)).import_transaction(
      external_id: "up_loan_inflow_1",
      amount: -150.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment Received",
      source: "up"
    )
    checking_entry = @adapter.import_transaction(
      external_id: "up_checking_outflow_1",
      amount: 150.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment",
      source: "up"
    )

    @family.auto_match_transfers!
    transfer = checking_entry.transaction.reload.transfer
    assert transfer.present?, "expected the two legs to be auto-matched"
    transfer.confirm!
    assert_equal "loan_payment", checking_entry.transaction.reload.kind

    # Up flags the outgoing leg as an internal transfer (transferAccount).
    @adapter.import_transaction(
      external_id: "up_checking_outflow_1",
      amount: 150.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment",
      source: "up",
      kind: "funds_movement"
    )

    assert_equal "loan_payment", checking_entry.transaction.reload.kind
  end

  test "re-importing a matched leg repairs a kind an earlier sync overwrote" do
    loan_adapter = Account::ProviderImportAdapter.new(accounts(:loan))
    loan_entry = loan_adapter.import_transaction(
      external_id: "plaid_loan_inflow_legacy",
      amount: -300.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment Received",
      source: "plaid"
    )
    @adapter.import_transaction(
      external_id: "plaid_checking_outflow_legacy",
      amount: 300.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment",
      source: "plaid"
    )
    @family.auto_match_transfers!
    assert loan_entry.transaction.reload.transfer.present?, "expected the two legs to be auto-matched"
    loan_entry.transaction.transfer.confirm!

    # State left behind by syncs before the fix: the matched inflow was
    # turned back into loan_payment.
    loan_entry.transaction.update_columns(kind: "loan_payment")

    loan_adapter.import_transaction(
      external_id: "plaid_loan_inflow_legacy",
      amount: -300.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment Received",
      source: "plaid"
    )

    assert_equal "funds_movement", loan_entry.transaction.reload.kind
  end

  test "a rejected match takes the account kind again on re-import" do
    loan_adapter = Account::ProviderImportAdapter.new(accounts(:loan))
    loan_entry = loan_adapter.import_transaction(
      external_id: "plaid_loan_inflow_rejected",
      amount: -120.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment Received",
      source: "plaid"
    )
    @adapter.import_transaction(
      external_id: "plaid_checking_outflow_rejected",
      amount: 120.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment",
      source: "plaid"
    )
    @family.auto_match_transfers!
    loan_entry.transaction.reload.transfer.reject!

    loan_adapter.import_transaction(
      external_id: "plaid_loan_inflow_rejected",
      amount: -120.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment Received",
      source: "plaid"
    )

    assert_nil loan_entry.transaction.reload.transfer
    assert_equal "loan_payment", loan_entry.transaction.kind
  end

  test "an unmatched provider leg still takes the provider kind on re-import" do
    entry = @adapter.import_transaction(
      external_id: "up_unmatched_1",
      amount: -40.00,
      currency: "USD",
      date: Date.current,
      name: "Round Up",
      source: "up"
    )
    assert_equal "standard", entry.transaction.kind

    @adapter.import_transaction(
      external_id: "up_unmatched_1",
      amount: -40.00,
      currency: "USD",
      date: Date.current,
      name: "Round Up",
      source: "up",
      kind: "funds_movement"
    )

    assert_equal "funds_movement", entry.transaction.reload.kind
  end

  test "deriving a matched leg's kind on re-import costs one query per row" do
    amounts = [ 150.00, 160.00, 170.00 ]
    amounts.each_with_index do |amount, i|
      Account::ProviderImportAdapter.new(accounts(:loan)).import_transaction(
        external_id: "up_loan_inflow_batch_#{i}", amount: -amount, currency: "USD",
        date: Date.current, name: "Loan Repayment Received", source: "up"
      )
      @adapter.import_transaction(
        external_id: "up_checking_outflow_batch_#{i}", amount: amount, currency: "USD",
        date: Date.current, name: "Loan Repayment", source: "up"
      )
    end
    @family.auto_match_transfers!
    Transfer.pending.find_each(&:confirm!)

    # Up flags the outgoing legs as internal transfers, so the kind is derived
    # from each leg's transfer; without the hint the adapter derives nothing.
    reimport = lambda do |kind|
      ActiveRecord::Base.uncached do
        capture_sql_queries do
          amounts.each_with_index do |amount, i|
            Account::ProviderImportAdapter.new(@account).import_transaction(
              external_id: "up_checking_outflow_batch_#{i}", amount: amount, currency: "USD",
              date: Date.current, name: "Loan Repayment", source: "up", kind: kind
            )
          end
        end
      end
    end

    without_derivation = reimport.call(nil)
    with_derivation = reimport.call("funds_movement")

    assert_equal without_derivation.size + amounts.size, with_derivation.size,
      "the transfer, its legs and their accounts should load in one query per row"
    amounts.each_index do |i|
      assert_equal "loan_payment", @account.entries.find_by!(external_id: "up_checking_outflow_batch_#{i}").transaction.kind
    end
  end

  test "updates existing transaction instead of creating duplicate" do
    # Create initial transaction
    entry = @adapter.import_transaction(
      external_id: "plaid_duplicate_test",
      amount: 100.00,
      currency: "USD",
      date: Date.today,
      name: "Original Name",
      source: "plaid"
    )

    # Import again with different data - should update, not create new
    assert_no_difference "@account.entries.count" do
      updated_entry = @adapter.import_transaction(
        external_id: "plaid_duplicate_test",
        amount: 200.00,
        currency: "USD",
        date: Date.today,
        name: "Updated Name",
        source: "plaid"
      )

      assert_equal entry.id, updated_entry.id
      assert_equal 200.00, updated_entry.amount
      assert_equal "Updated Name", updated_entry.name
    end
  end

  test "keeps a locked date and amount on re-import" do
    entry = @adapter.import_transaction(
      external_id: "plaid_locked_financials",
      amount: 100.00,
      currency: "USD",
      date: Date.current - 3.days,
      name: "Original Name",
      source: "plaid"
    )

    # A user edit that locks the fields without marking the entry user_modified,
    # as PATCH /api/v1/transactions/:id does when user_modified is not sent.
    entry.update!(date: Date.current - 1.day, amount: 80.00)
    entry.lock_saved_attributes!
    assert_not entry.reload.user_modified?

    updated_entry = @adapter.import_transaction(
      external_id: "plaid_locked_financials",
      amount: 100.00,
      currency: "EUR",
      date: Date.current - 3.days,
      name: "Provider Name",
      source: "plaid"
    )

    assert_equal entry.id, updated_entry.id
    assert_equal Date.current - 1.day, updated_entry.reload.date
    assert_equal 80.00, updated_entry.amount
    assert_equal "USD", updated_entry.currency
    assert_equal "Provider Name", updated_entry.name
  end

  test "classifies a re-imported loan entry by its locked amount, not the provider's" do
    loan_adapter = Account::ProviderImportAdapter.new(accounts(:loan))
    entry = loan_adapter.import_transaction(
      external_id: "plaid_loan_locked_amount",
      amount: -200.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment",
      source: "plaid"
    )
    assert_equal "loan_payment", entry.transaction.kind

    entry.update!(amount: 50.00)
    entry.lock_saved_attributes!
    entry.transaction.update!(kind: "standard")

    loan_adapter.import_transaction(
      external_id: "plaid_loan_locked_amount",
      amount: -200.00,
      currency: "USD",
      date: Date.current,
      name: "Loan Repayment",
      source: "plaid"
    )

    assert_equal 50.00, entry.reload.amount
    assert_equal "standard", entry.transaction.kind
  end

  test "updates an unlocked amount while keeping a locked date" do
    entry = @adapter.import_transaction(
      external_id: "plaid_locked_date_only",
      amount: 100.00,
      currency: "USD",
      date: Date.current - 3.days,
      name: "Original Name",
      source: "plaid"
    )

    entry.update!(date: Date.current - 1.day)
    entry.lock_saved_attributes!

    updated_entry = @adapter.import_transaction(
      external_id: "plaid_locked_date_only",
      amount: 120.00,
      currency: "USD",
      date: Date.current - 3.days,
      name: "Original Name",
      source: "plaid"
    )

    assert_equal Date.current - 1.day, updated_entry.reload.date
    assert_equal 120.00, updated_entry.amount
  end

  test "allows same external_id from different sources without collision" do
    # Create transaction from SimpleFin with ID "transaction_123"
    simplefin_entry = @adapter.import_transaction(
      external_id: "transaction_123",
      amount: 100.00,
      currency: "USD",
      date: Date.today,
      name: "SimpleFin Transaction",
      source: "simplefin"
    )

    # Create transaction from Plaid with same ID "transaction_123" - should NOT collide
    # because external_id is unique per (account, source) combination
    assert_difference "@account.entries.count", 1 do
      plaid_entry = @adapter.import_transaction(
        external_id: "transaction_123",
        amount: 200.00,
        currency: "USD",
        date: Date.today,
        name: "Plaid Transaction",
        source: "plaid"
      )

      # Should be different entries
      assert_not_equal simplefin_entry.id, plaid_entry.id
      assert_equal "simplefin", simplefin_entry.source
      assert_equal "plaid", plaid_entry.source
      assert_equal "transaction_123", simplefin_entry.external_id
      assert_equal "transaction_123", plaid_entry.external_id
    end
  end

  test "raises error when external_id is missing" do
    exception = assert_raises(ArgumentError) do
      @adapter.import_transaction(
        external_id: "",
        amount: 100.00,
        currency: "USD",
        date: Date.today,
        name: "Test",
        source: "plaid"
      )
    end

    assert_equal "external_id is required", exception.message
  end

  test "raises error when source is missing" do
    exception = assert_raises(ArgumentError) do
      @adapter.import_transaction(
        external_id: "test_123",
        amount: 100.00,
        currency: "USD",
        date: Date.today,
        name: "Test",
        source: ""
      )
    end

    assert_equal "source is required", exception.message
  end

  test "finds or creates merchant with all data" do
    assert_difference "ProviderMerchant.count", 1 do
      merchant = @adapter.find_or_create_merchant(
        provider_merchant_id: "plaid_merchant_123",
        name: "Test Merchant",
        source: "plaid",
        website_url: "https://example.com",
        logo_url: "https://example.com/logo.png"
      )

      assert_equal "Test Merchant", merchant.name
      assert_equal "plaid", merchant.source
      assert_equal "plaid_merchant_123", merchant.provider_merchant_id
      assert_equal "https://example.com", merchant.website_url
      assert_equal "https://example.com/logo.png", merchant.logo_url
    end
  end

  # Issue #2925: Akahu (and sometimes Plaid) supply a website but no logo.
  test "creates a website-only merchant with a Brandfetch logo" do
    Setting.stubs(:brand_fetch_client_id).returns("test_client_id")
    Setting.stubs(:brand_fetch_logo_size).returns(40)

    merchant = @adapter.find_or_create_merchant(
      provider_merchant_id: "akahu_merchant_123",
      name: "Countdown",
      source: "akahu",
      website_url: "https://www.countdown.co.nz"
    )

    assert_equal "https://cdn.brandfetch.io/countdown.co.nz/icon/fallback/lettermark/w/40/h/40?c=test_client_id", merchant.logo_url
  end

  test "returns nil when merchant data is insufficient" do
    merchant = @adapter.find_or_create_merchant(
      provider_merchant_id: "",
      name: "",
      source: "plaid"
    )

    assert_nil merchant
  end

  test "finds existing merchant instead of creating duplicate" do
    existing_merchant = ProviderMerchant.create!(
      provider_merchant_id: "existing_123",
      name: "Existing Merchant",
      source: "plaid"
    )

    assert_no_difference "ProviderMerchant.count" do
      merchant = @adapter.find_or_create_merchant(
        provider_merchant_id: "existing_123",
        name: "Existing Merchant",
        source: "plaid"
      )

      assert_equal existing_merchant.id, merchant.id
    end
  end

  test "updates account balance" do
    @adapter.update_balance(
      balance: 5000.00,
      cash_balance: 4500.00,
      source: "plaid"
    )

    @account.reload
    assert_equal 5000.00, @account.balance
    assert_equal 4500.00, @account.cash_balance
  end

  test "updates account balance without cash_balance" do
    @adapter.update_balance(
      balance: 3000.00,
      source: "simplefin"
    )

    @account.reload
    assert_equal 3000.00, @account.balance
    assert_equal 3000.00, @account.cash_balance
  end

  test "imports holding with all parameters" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    # Use a date that doesn't conflict with fixtures (fixtures use today and 1.day.ago)
    holding_date = Date.today - 2.days

    assert_difference "investment_account.holdings.count", 1 do
      holding = adapter.import_holding(
        security: security,
        quantity: 10.5,
        amount: 1575.00,
        currency: "USD",
        date: holding_date,
        price: 150.00,
        source: "plaid"
      )

      assert_equal security.id, holding.security_id
      assert_equal 10.5, holding.qty
      assert_equal 1575.00, holding.amount
      assert_equal 150.00, holding.price
      assert_equal holding_date, holding.date
    end
  end

  test "raises error when security is missing for holding import" do
    exception = assert_raises(ArgumentError) do
      @adapter.import_holding(
        security: nil,
        quantity: 10,
        amount: 1000,
        currency: "USD",
        date: Date.today,
        source: "plaid"
      )
    end

    assert_equal "security is required", exception.message
  end

  test "an imported coin transfer into a goal-linked crypto account resolves its transfer pledge" do
    crypto = accounts(:crypto)
    goal = goals(:vacation_italy)
    goal.goal_accounts.find_or_create_by!(account: crypto)
    pledge = GoalPledge.create!(goal: goal, account: crypto, amount: 200, currency: "USD", kind: "transfer",
                                status: "open", expires_at: 7.days.from_now)
    btc = Security.find_or_create_by!(ticker: "CRYPTO:BTC") { |s| s.name = "Bitcoin" }

    entry = Account::ProviderImportAdapter.new(crypto).import_trade(
      security: btc, quantity: BigDecimal("0.004"), price: 50_000, amount: 0, currency: "USD",
      date: Date.current, external_id: "onchain-in-1", source: "onchain_wallet", activity_label: Trade::TRANSFER_LABEL
    )

    assert_equal "matched", pledge.reload.status
    assert_equal pledge.id, entry.trade.reload.extra.dig("goal", "pledge_id")
  end

  test "an imported coin transfer on a crypto account linked to no goal runs no reconcile" do
    crypto = accounts(:crypto)
    GoalAccount.where(account: crypto).delete_all
    btc = Security.find_or_create_by!(ticker: "CRYPTO:BTC") { |s| s.name = "Bitcoin" }
    GoalPledge::Reconciler.any_instance.expects(:run).never

    Account::ProviderImportAdapter.new(crypto).import_trade(
      security: btc, quantity: BigDecimal("0.004"), price: 50_000, amount: 0, currency: "USD",
      date: Date.current, external_id: "onchain-in-2", source: "onchain_wallet", activity_label: Trade::TRANSFER_LABEL
    )
  end

  test "imports trade with all parameters" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    assert_difference "investment_account.entries.count", 1 do
      entry = adapter.import_trade(
        security: security,
        quantity: 5,
        price: 150.00,
        amount: 754.95,
        fee: 4.95,
        currency: "USD",
        date: Date.today,
        source: "plaid"
      )

      assert_kind_of Trade, entry.entryable
      assert_equal 5, entry.entryable.qty
      assert_equal 150.00, entry.entryable.price
      assert_equal BigDecimal("4.95"), entry.entryable.fee
      assert_equal BigDecimal("754.95"), entry.amount
      assert_match(/Buy.*5.*shares/i, entry.name)
    end
  end

  test "imports trade with provider exchange rate" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    entry = adapter.import_trade(
      security: security,
      quantity: 5,
      price: 150.00,
      amount: 750.00,
      currency: "USD",
      date: Date.today,
      source: "plaid",
      exchange_rate: 0.91
    )

    assert_equal 0.91, entry.entryable.exchange_rate
  end

  test "re-importing a trade keeps the label of a user-modified entry and relabels an untouched one" do
    adapter = Account::ProviderImportAdapter.new(accounts(:investment))
    import = ->(external_id) do
      adapter.import_trade(external_id: external_id, security: securities(:aapl), quantity: 1, price: 100, amount: 100,
                           currency: "USD", date: Date.current, source: "plaid", activity_label: "Reinvestment")
    end
    edited = import.call("plaid_label_user")
    untouched = import.call("plaid_label_sync")
    [ edited, untouched ].each { |entry| entry.trade.update!(investment_activity_label: "Buy") }
    edited.mark_user_modified!

    import.call("plaid_label_user")
    import.call("plaid_label_sync")

    assert_equal [ "Buy", "Reinvestment" ], [ edited, untouched ].map { |entry| entry.trade.reload.investment_activity_label }
  end

  # So user-entered fees aren't erased by syncing from providers that don't report fees
  test "preserves existing trade fee when reimport omits it" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    aapl = securities(:aapl)

    entry = adapter.import_trade(
      external_id: "plaid_trade_fee_preserved",
      security: aapl,
      quantity: 5,
      price: 150.00,
      amount: 754.95,
      fee: 4.95,
      currency: "USD",
      date: Date.today,
      source: "plaid"
    )

    updated_entry = adapter.import_trade(
      external_id: "plaid_trade_fee_preserved",
      security: aapl,
      quantity: 5,
      price: 150.00,
      amount: 754.95,
      currency: "USD",
      date: Date.today,
      source: "plaid"
    )

    assert_equal entry.id, updated_entry.id
    assert_equal BigDecimal("4.95"), updated_entry.entryable.reload.fee
  end

  test "raises error when security is missing for trade import" do
    exception = assert_raises(ArgumentError) do
      @adapter.import_trade(
        security: nil,
        quantity: 5,
        price: 100,
        amount: 500,
        currency: "USD",
        date: Date.today,
        source: "plaid"
      )
    end

    assert_equal "security is required", exception.message
  end

  test "stores account_provider_id when importing holding" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)
    account_provider = AccountProvider.create!(
      account: investment_account,
      provider: plaid_accounts(:one)
    )

    holding = adapter.import_holding(
      security: security,
      quantity: 10,
      amount: 1500,
      currency: "USD",
      date: Date.today - 10.days,
      price: 150,
      source: "plaid",
      account_provider_id: account_provider.id
    )

    assert_equal account_provider.id, holding.account_provider_id
  end

  # The provider's price replaces a calculated one priced at 1:1, so the
  # row no longer carries that mark.
  test "a provider price clears the parity mark on a calculated holding it replaces" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)
    date = Date.today - 10.days
    calculated = investment_account.holdings.create!(security: security, date: date, qty: 10, price: 140, amount: 1400, currency: "USD", price_at_parity: true)

    holding = adapter.import_holding(security: security, quantity: 10, amount: 1500, currency: "USD", date: date, price: 150, source: "plaid")

    assert_equal calculated.id, holding.id
    assert_equal false, calculated.reload.price_at_parity
  end

  test "a provider adopting a calculated holding on collision clears its parity mark" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)
    date = Date.today - 10.days
    account_provider = AccountProvider.create!(account: investment_account, provider: plaid_accounts(:one))
    calculated = investment_account.holdings.create!(security: security, date: date, qty: 10, price: 140, amount: 1400, currency: "USD", price_at_parity: true)

    holding = adapter.import_holding(security: security, quantity: 10, amount: 1500, currency: "USD", date: date, price: 150, source: "plaid", external_id: "ext-parity", account_provider_id: account_provider.id)

    calculated.reload
    assert_equal calculated.id, holding.id
    assert_equal account_provider.id, calculated.account_provider_id
    assert_equal false, calculated.price_at_parity
  end

  test "keeps same-day holdings of one ticker listed on two exchanges apart" do
    account, adapter, account_provider = provider_holding_setup
    nyse = Security.create!(ticker: "DUAL", name: "Dual Holdings Inc", exchange_operating_mic: "XNYS")
    paris = Security.create!(ticker: "DUAL", name: "Duale SA", exchange_operating_mic: "XPAR")

    [ nyse, paris ].each do |security|
      adapter.import_holding(
        security: security,
        quantity: 10,
        amount: 1000,
        currency: "USD",
        date: Date.current,
        price: 100,
        external_id: "lot_#{security.exchange_operating_mic}",
        source: "plaid",
        account_provider_id: account_provider.id
      )
    end

    today = account.holdings.where(date: Date.current, security: [ nyse, paris ])
    assert_equal [ [ nyse.id, nyse.id ], [ paris.id, paris.id ] ].sort, today.pluck(:security_id, :provider_security_id).sort
  end

  test "a ticker without an exchange does not take over one of two listings held" do
    account, adapter, account_provider = provider_holding_setup
    nyse = Security.create!(ticker: "DUAL", name: "Dual Holdings Inc", exchange_operating_mic: "XNYS")
    paris = Security.create!(ticker: "DUAL", name: "Duale SA", exchange_operating_mic: "XPAR")
    bare = Security.create!(ticker: "DUAL", name: "Dual")

    [ [ nyse, 10 ], [ paris, 10 ], [ bare, 5 ] ].each do |security, qty|
      adapter.import_holding(
        security: security, quantity: qty, amount: qty * 100, currency: "USD", date: Date.current, price: 100,
        external_id: "lot_#{security.id}", source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ 10, 10 ], account.holdings.where(date: Date.current, security: [ nyse, paris ]).order(:id).pluck(:qty).map(&:to_i)
  end

  test "a ticker without an exchange does not take over one of two listings stored without an id" do
    account, adapter, account_provider = provider_holding_setup
    nyse = Security.create!(ticker: "DUAL", name: "Dual Holdings Inc", exchange_operating_mic: "XNYS")
    paris = Security.create!(ticker: "DUAL", name: "Duale SA", exchange_operating_mic: "XPAR")
    bare = Security.create!(ticker: "DUAL", name: "Dual")

    [ [ nyse, 10, nil ], [ paris, 10, nil ], [ bare, 5, "lot_bare" ] ].each do |security, qty, external_id|
      adapter.import_holding(
        security: security, quantity: qty, amount: qty * 100, currency: "USD", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ [ bare.id, 5 ], [ nyse.id, 10 ], [ paris.id, 10 ] ].sort,
      account.holdings.where(date: Date.current).where(provider_security: [ nyse, paris, bare ]).pluck(:provider_security_id, :qty).map { |id, qty| [ id, qty.to_i ] }.sort
  end

  # Two rows can share a provider security once one was remapped to another.
  test "a listing does not claim one of two rows stored without an id or an exchange" do
    account, adapter, account_provider = provider_holding_setup
    blank = Security.create!(ticker: "TWOB", name: "Two Blank")
    listed = Security.create!(ticker: "TWOB", name: "Two Blank", exchange_operating_mic: "XNAS")
    remapped = Security.create!(ticker: "TWOR", name: "Remapped")
    rows = [ blank, remapped ].map do |security|
      account.holdings.create!(security: security, provider_security: blank, date: Date.current, currency: "USD",
        qty: 10, price: 100, amount: 1000, account_provider_id: account_provider.id)
    end

    adapter.import_holding(
      security: listed, quantity: 7, amount: 700, currency: "USD", date: Date.current, price: 100,
      external_id: "lot_listed", source: "plaid", account_provider_id: account_provider.id
    )

    assert_equal [ nil, nil ], rows.map { |row| row.reload.external_id }
    assert_equal [ 7 ], account.holdings.where(external_id: "lot_listed").pluck(:qty).map(&:to_i)
  end

  test "a listing does not claim one of two rows stored without an id on its exchange" do
    account, adapter, account_provider = provider_holding_setup
    # A provider security stored under the venue's legacy code, and the canonical listing.
    listed = Security.create!(ticker: "TWOL", name: "Two Listed", exchange_operating_mic: "XWAR").tap { |s| s.update_column(:exchange_operating_mic, "WAR") }
    incoming = Security.create!(ticker: "TWOL", name: "Two Listed", exchange_operating_mic: "XWAR")
    remapped = Security.create!(ticker: "TWOR2", name: "Remapped")
    rows = [ listed, remapped ].map do |security|
      account.holdings.create!(security: security, provider_security: listed, date: Date.current, currency: "USD",
        qty: 10, price: 100, amount: 1000, account_provider_id: account_provider.id)
    end

    adapter.import_holding(
      security: incoming, quantity: 7, amount: 700, currency: "USD", date: Date.current, price: 100,
      external_id: "lot_incoming", source: "plaid", account_provider_id: account_provider.id
    )

    assert_equal [ nil, nil ], rows.map { |row| row.reload.external_id }
    assert_equal [ 7 ], account.holdings.where(external_id: "lot_incoming").pluck(:qty).map(&:to_i)
  end

  test "a listing on another exchange keeps a same-ticker row stored without an id apart" do
    account, adapter, account_provider = provider_holding_setup
    nyse = Security.create!(ticker: "DUAL", name: "Dual Holdings Inc", exchange_operating_mic: "XNYS")
    paris = Security.create!(ticker: "DUAL", name: "Duale SA", exchange_operating_mic: "XPAR")

    [ [ nyse, 10, nil ], [ paris, 7, "lot_paris" ] ].each do |security, qty, external_id|
      adapter.import_holding(
        security: security, quantity: qty, amount: qty * 100, currency: "USD", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ [ nyse.id, 10, nil ], [ paris.id, 7, "lot_paris" ] ].sort_by(&:to_s),
      account.holdings.where(date: Date.current, provider_security: [ nyse, paris ]).pluck(:provider_security_id, :qty, :external_id).map { |id, qty, ext| [ id, qty.to_i, ext ] }.sort_by(&:to_s)
  end

  test "matches a same-day holding stored without an id under a lower-case legacy exchange code" do
    account, adapter, account_provider = provider_holding_setup
    legacy = Security.create!(ticker: "WLEG", name: "Warsaw Legacy", exchange_operating_mic: "XWAR").tap { |s| s.update_column(:exchange_operating_mic, "war") }
    canonical = Security.create!(ticker: "WLEG", name: "Warsaw Legacy", exchange_operating_mic: "XWAR")

    [ [ legacy, nil ], [ canonical, "lot_canonical" ] ].each do |security, external_id|
      adapter.import_holding(
        security: security, quantity: 10, amount: 1000, currency: "PLN", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ "lot_canonical" ], account.holdings.where(date: Date.current, provider_security: [ legacy, canonical ]).pluck(:external_id)
  end

  test "matches a same-day holding stored with a blank id" do
    account, adapter, account_provider = provider_holding_setup
    bare = Security.create!(ticker: "BLNK", name: "Blank Id Fund")
    listed = Security.create!(ticker: "BLNK", name: "Blank Id Fund", exchange_operating_mic: "XNAS")

    [ [ bare, "" ], [ listed, "lot_listed" ] ].each do |security, external_id|
      adapter.import_holding(
        security: security, quantity: 10, amount: 1000, currency: "USD", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ "lot_listed" ], account.holdings.where(date: Date.current, provider_security: [ bare, listed ]).pluck(:external_id)
  end

  test "matches a same-day holding stored without an id whose provider security has a blank exchange" do
    account, adapter, account_provider = provider_holding_setup
    blank = Security.create!(ticker: "SAMEB", name: "Same Fund")
    blank.update_column(:exchange_operating_mic, "")
    listed = Security.create!(ticker: "SAMEB", name: "Same Fund", exchange_operating_mic: "XNAS")

    [ [ blank, nil ], [ listed, "lot_listed" ] ].each do |security, external_id|
      adapter.import_holding(
        security: security, quantity: 10, amount: 1000, currency: "USD", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ "lot_listed" ], account.holdings.where(date: Date.current, provider_security: [ blank, listed ]).pluck(:external_id)
  end

  # External ids are unique per account, so a row with an id of its own is
  # another position, whatever its exchange.
  test "a listing without an exchange keeps a same-ticker position on another exchange apart" do
    account, adapter, account_provider = provider_holding_setup
    bare = Security.create!(ticker: "DUAL", name: "Dual Holdings Inc")
    paris = Security.create!(ticker: "DUAL", name: "Duale SA", exchange_operating_mic: "XPAR")

    [ [ bare, 10, "lot_nyse" ], [ paris, 7, "lot_paris" ] ].each do |security, qty, external_id|
      adapter.import_holding(
        security: security, quantity: qty, amount: qty * 100, currency: "USD", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ [ bare.id, 10, "lot_nyse" ], [ paris.id, 7, "lot_paris" ] ].sort,
      account.holdings.where(date: Date.current, provider_security: [ bare, paris ]).pluck(:provider_security_id, :qty, :external_id).map { |id, qty, ext| [ id, qty.to_i, ext ] }.sort
  end

  test "a position without an exchange stays apart from a same-ticker listing held with an id" do
    account, adapter, account_provider = provider_holding_setup
    paris = Security.create!(ticker: "DUAL", name: "Duale SA", exchange_operating_mic: "XPAR")
    bare = Security.create!(ticker: "DUAL", name: "Dual Holdings Inc")

    [ [ paris, 7, "lot_paris" ], [ bare, 10, "lot_nyse" ] ].each do |security, qty, external_id|
      adapter.import_holding(
        security: security, quantity: qty, amount: qty * 100, currency: "USD", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: account_provider.id
      )
    end

    assert_equal [ [ bare.id, 10, "lot_nyse" ], [ paris.id, 7, "lot_paris" ] ].sort,
      account.holdings.where(date: Date.current, provider_security: [ bare, paris ]).pluck(:provider_security_id, :qty, :external_id).map { |id, qty, ext| [ id, qty.to_i, ext ] }.sort
  end

  test "a holding another provider already has today leaves the account saveable" do
    account, adapter, account_provider = provider_holding_setup
    other_provider = AccountProvider.create!(account: account, provider: snaptrade_accounts(:vanguard_ira))
    security = Security.create!(ticker: "XPRV", name: "Cross Provider Fund")

    [ [ account_provider, "lot_a" ], [ other_provider, "lot_b" ] ].each do |provider, external_id|
      adapter.import_holding(
        security: security, quantity: 10, amount: 1000, currency: "USD", date: Date.current, price: 100,
        external_id: external_id, source: "plaid", account_provider_id: provider.id
      )
    end

    assert_nothing_raised { account.update!(cash_balance: 0) }
    assert_equal 1, account.holdings.where(security: security, date: Date.current).count
  end

  test "a provider row that collides with a calculated row leaves the account saveable" do
    account, adapter, account_provider = provider_holding_setup
    security = Security.create!(ticker: "CLSH", name: "Collision Fund")
    account.holdings.create!(security: security, date: Date.current, currency: "USD", qty: 3, price: 100, amount: 300)

    holding = adapter.import_holding(
      security: security,
      quantity: 10,
      amount: 1000,
      currency: "USD",
      date: Date.current,
      price: 100,
      external_id: "lot_collision",
      source: "plaid",
      account_provider_id: account_provider.id
    )

    assert_equal [ account_provider.id, 10 ], holding.reload.values_at(:account_provider_id, :qty)
    assert_nothing_raised { account.update!(cash_balance: 0) }
    assert_equal 1, account.holdings.where(security: security, date: Date.current).count
  end

  test "a holding that fails validation leaves the account saveable" do
    account, adapter, account_provider = provider_holding_setup
    security = Security.create!(ticker: "SHRT", name: "Short Position Fund")

    assert_raises(ActiveRecord::RecordInvalid) do
      adapter.import_holding(
        security: security, quantity: -5, amount: -500, currency: "USD", date: Date.current, price: 100,
        external_id: "lot_short", source: "simplefin", account_provider_id: account_provider.id
      )
    end

    assert_nothing_raised { account.update!(cash_balance: 0) }
    assert_not account.holdings.where(security: security).exists?
  end

  test "matches a same-day holding stored without an id whose ticker resolved without an exchange" do
    account, adapter, account_provider = provider_holding_setup
    bare = Security.create!(ticker: "SAME", name: "Same Fund")
    listed = Security.create!(ticker: "SAME", name: "Same Fund", exchange_operating_mic: "XNAS")

    [ [ bare, nil ], [ listed, "lot_listed" ] ].each do |security, external_id|
      adapter.import_holding(
        security: security,
        quantity: 10,
        amount: 1000,
        currency: "USD",
        date: Date.current,
        price: 100,
        external_id: external_id,
        source: "plaid",
        account_provider_id: account_provider.id
      )
    end

    assert_equal [ "lot_listed" ], account.holdings.where(date: Date.current, provider_security: [ bare, listed ]).pluck(:external_id)
  end

  test "carries a remapped security forward to the next day's holding" do
    account, adapter, account_provider = provider_holding_setup
    reported = Security.create!(ticker: "RPTD", name: "Reported Fund")
    chosen = Security.create!(ticker: "CHSN", name: "Chosen Fund")
    first_day = 20.days.ago.to_date

    import_daily_holding(adapter, account_provider, reported, first_day).remap_security!(chosen)
    next_day = import_daily_holding(adapter, account_provider, reported, first_day + 1)

    assert_equal chosen.id, next_day.security_id
    assert_equal reported.id, next_day.provider_security_id
    assert next_day.security_locked?
    assert_equal 2, account.holdings.where(security: chosen).count
  end

  test "carries a locked cost basis forward to the next day's holding" do
    _account, adapter, account_provider = provider_holding_setup
    security = Security.create!(ticker: "LCKD", name: "Locked Basis Fund")
    first_day = 20.days.ago.to_date

    import_daily_holding(adapter, account_provider, security, first_day).set_manual_cost_basis!(42)
    next_day = import_daily_holding(adapter, account_provider, security, first_day + 1, cost_basis: 10)

    assert_equal 42, next_day.cost_basis
    assert_equal "manual", next_day.cost_basis_source
    assert next_day.cost_basis_locked?
    assert next_day.cost_basis_carried?, "a copy of the user's lock, not a lock of their own"
  end

  test "does not revive a correction the user has since undone" do
    _account, adapter, account_provider = provider_holding_setup
    security = Security.create!(ticker: "UNDO", name: "Unlocked Basis Fund")
    first_day = 20.days.ago.to_date

    import_daily_holding(adapter, account_provider, security, first_day).set_manual_cost_basis!(42)
    import_daily_holding(adapter, account_provider, security, first_day + 1).unlock_cost_basis!
    third_day = import_daily_holding(adapter, account_provider, security, first_day + 2, cost_basis: 10)

    assert_equal 10, third_day.cost_basis
    assert_equal "provider", third_day.cost_basis_source
    assert_not third_day.cost_basis_locked?
  end

  test "a second same-day import of a remapped position's provider row updates today's row" do
    account, adapter, account_provider = provider_holding_setup
    original = Security.create!(ticker: "DUPE", name: "Provider Row")
    chosen = Security.create!(ticker: "DUPE", name: "Chosen Row", exchange_operating_mic: "XNYS")
    yesterday = Date.current - 1

    import_holding_without_external_id(adapter, account_provider, original, yesterday).remap_security!(chosen)
    import_holding_without_external_id(adapter, account_provider, original, Date.current)

    assert_nothing_raised do
      import_holding_without_external_id(adapter, account_provider, original, Date.current, quantity: 12)
    end

    today = account.holdings.where(security: [ original, chosen ], date: Date.current, currency: "USD")
    assert_equal [ chosen.id ], today.pluck(:security_id)
    assert_equal 12, today.first.qty
  end

  test "a remapped position's chosen row carries the lock and the original provider row forward" do
    account, adapter, account_provider = provider_holding_setup
    original = Security.create!(ticker: "PICK", name: "Provider Row")
    chosen = Security.create!(ticker: "PICK", name: "Chosen Row", exchange_operating_mic: "XNYS")
    yesterday = Date.current - 1

    earlier = import_holding_without_external_id(adapter, account_provider, original, yesterday)
    earlier.remap_security!(chosen)
    earlier.set_manual_cost_basis!(42)

    today = import_holding_without_external_id(adapter, account_provider, chosen, Date.current, cost_basis: 10)

    assert_equal chosen.id, today.security_id
    assert today.security_locked?
    assert_equal original.id, today.provider_security_id
    assert_equal 42, today.cost_basis
    assert today.cost_basis_locked?
    assert_equal 1, account.holdings.where(security: [ original, chosen ], date: Date.current).count
  end

  # Chained remaps: the user moved the provider's A onto B, and the provider's B
  # onto C. An incoming B matches yesterday's B->C row by provider security and
  # the A->B row as a correction locked to B, both on the same date. The
  # provider-security match is the position B came from, so it wins. The A->B
  # row is created first and has the lower id, so neither insertion order nor
  # an id tiebreak alone would return the right one.
  test "a chained remap carries forward the row the provider security came from" do
    account, adapter, account_provider = provider_holding_setup
    first = Security.create!(ticker: "CHNA", name: "Provider A")
    middle = Security.create!(ticker: "CHNB", name: "Provider B, chosen for A")
    last = Security.create!(ticker: "CHNC", name: "Chosen for B")
    yesterday = Date.current - 1
    account.holdings.create!(
      id: "00000000-0000-4000-8000-000000000001", security: middle, provider_security: first, security_locked: true, account_provider: account_provider,
      date: yesterday, currency: "USD", qty: 1, price: 10, amount: 10, cost_basis: 11, cost_basis_locked: true
    )
    account.holdings.create!(
      id: "ffffffff-ffff-4fff-bfff-ffffffffffff", security: last, provider_security: middle, security_locked: true, account_provider: account_provider,
      date: yesterday, currency: "USD", qty: 2, price: 10, amount: 20, cost_basis: 22, cost_basis_locked: true
    )

    today = import_holding_without_external_id(adapter, account_provider, middle, Date.current)

    assert_equal last.id, today.security_id
    assert_equal middle.id, today.provider_security_id
    assert_equal 22, today.cost_basis
  end

  test "another provider's same-day row with that provider security is not claimed" do
    account, adapter, account_provider = provider_holding_setup
    other_provider = AccountProvider.create!(account: account, provider: snaptrade_accounts(:vanguard_ira))
    original = Security.create!(ticker: "MINE", name: "Provider Row")
    chosen = Security.create!(ticker: "MINE", name: "Chosen Row", exchange_operating_mic: "XNYS")
    others = account.holdings.create!(
      security: chosen, provider_security: original, security_locked: true, account_provider: other_provider,
      date: Date.current, currency: "USD", qty: 5, price: 100, amount: 500
    )

    ours = import_holding_without_external_id(adapter, account_provider, original, Date.current)

    assert_not_equal others.id, ours.id
    assert_equal original.id, ours.security_id
    assert_equal account_provider.id, ours.account_provider_id
    others.reload
    assert_equal 5, others.qty
    assert_equal other_provider.id, others.account_provider_id
  end

  test "an unlocked earlier row on the chosen security is not treated as a correction" do
    account, adapter, account_provider = provider_holding_setup
    original = Security.create!(ticker: "OPEN", name: "Provider Row")
    chosen = Security.create!(ticker: "OPEN", name: "Chosen Row", exchange_operating_mic: "XNYS")
    account.holdings.create!(
      security: chosen, provider_security: original, security_locked: false, account_provider: account_provider,
      date: Date.current - 1, currency: "USD", qty: 10, price: 100, amount: 1000,
      cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )

    today = import_holding_without_external_id(adapter, account_provider, chosen, Date.current, cost_basis: 10)

    assert_not today.security_locked?
    assert_equal chosen.id, today.provider_security_id
    assert_equal 10, today.cost_basis
    assert_equal "provider", today.cost_basis_source
    assert_not today.cost_basis_locked?
  end

  test "does not delete future holdings when can_delete_holdings? returns false" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    # Create a future holding
    future_holding = investment_account.holdings.create!(
      security: security,
      qty: 5,
      amount: 750,
      currency: "USD",
      date: Date.today + 30.days,
      price: 150
    )

    # Mock can_delete_holdings? to return false
    investment_account.expects(:can_delete_holdings?).returns(false)

    # Import a holding with delete_future_holdings flag
    adapter.import_holding(
      security: security,
      quantity: 10,
      amount: 1500,
      currency: "USD",
      date: Date.today,
      price: 150,
      source: "plaid",
      delete_future_holdings: true
    )

    # Future holding should still exist
    assert Holding.exists?(future_holding.id)
  end

  test "deletes only holdings from same provider when account_provider_id is provided" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    # Create an account provider
    plaid_account = PlaidAccount.create!(
      current_balance: 1000,
      available_balance: 1000,
      currency: "USD",
      name: "Test Plaid Account",
      plaid_item: plaid_items(:one),
      plaid_id: "acc_mock_test_1",
      plaid_type: "investment",
      plaid_subtype: "brokerage"
    )

    provider = AccountProvider.create!(
      account: investment_account,
      provider: plaid_account
    )

    # Create future holdings - one from the provider, one without a provider
    future_holding_with_provider = investment_account.holdings.create!(
      security: security,
      qty: 5,
      amount: 750,
      currency: "USD",
      date: Date.today + 120.days,
      price: 150,
      account_provider_id: provider.id
    )

    future_holding_without_provider = investment_account.holdings.create!(
      security: security,
      qty: 3,
      amount: 450,
      currency: "USD",
      date: Date.today + 2.days,
      price: 150,
      account_provider_id: nil
    )

    # Mock can_delete_holdings? to return true
    investment_account.expects(:can_delete_holdings?).returns(true)

    # Import a holding with provider ID and delete_future_holdings flag
    adapter.import_holding(
      security: security,
      quantity: 10,
      amount: 1500,
      currency: "USD",
      date: Date.today - 10.days,
      price: 150,
      source: "plaid",
      account_provider_id: provider.id,
      delete_future_holdings: true
    )

    # Only the holding from the same provider should be deleted
    assert_not Holding.exists?(future_holding_with_provider.id)
    assert Holding.exists?(future_holding_without_provider.id)
  end

  test "deletes all future holdings when account_provider_id is not provided and can_delete_holdings? returns true" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    # Create two future holdings
    future_holding_1 = investment_account.holdings.create!(
      security: security,
      qty: 5,
      amount: 750,
      currency: "USD",
      date: Date.today + 121.days,
      price: 150
    )

    future_holding_2 = investment_account.holdings.create!(
      security: security,
      qty: 3,
      amount: 450,
      currency: "USD",
      date: Date.today + 2.days,
      price: 150
    )

    # Mock can_delete_holdings? to return true
    investment_account.expects(:can_delete_holdings?).returns(true)

    # Import a holding without account_provider_id
    adapter.import_holding(
      security: security,
      quantity: 10,
      amount: 1500,
      currency: "USD",
      date: Date.today,
      price: 150,
      source: "plaid",
      delete_future_holdings: true
    )

    # All future holdings should be deleted
    assert_not Holding.exists?(future_holding_1.id)
    assert_not Holding.exists?(future_holding_2.id)
  end

  test "updates existing trade attributes instead of keeping stale data" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    aapl = securities(:aapl)
    msft = securities(:msft)

    # Create initial trade
    entry = adapter.import_trade(
      external_id: "plaid_trade_123",
      security: aapl,
      quantity: 5,
      price: 150.00,
      amount: 750.00,
      currency: "USD",
      date: Date.today,
      source: "plaid"
    )

    # Import again with updated attributes - should update Trade, not keep stale data
    assert_no_difference "investment_account.entries.count" do
      updated_entry = adapter.import_trade(
        external_id: "plaid_trade_123",
        security: msft,
        quantity: 10,
        price: 200.00,
        amount: 2000.00,
        currency: "USD",
        date: Date.today,
        source: "plaid",
        exchange_rate: 0.95
      )

      assert_equal entry.id, updated_entry.id
      # Trade attributes should be updated
      assert_equal msft.id, updated_entry.entryable.security_id
      assert_equal 10, updated_entry.entryable.qty
      assert_equal 200.00, updated_entry.entryable.price
      assert_equal "USD", updated_entry.entryable.currency
      assert_equal 0.95, updated_entry.entryable.exchange_rate
      # Entry attributes should also be updated
      assert_equal 2000.00, updated_entry.amount
    end
  end

  test "preserves existing exchange rate when reimport omits it" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    aapl = securities(:aapl)

    entry = adapter.import_trade(
      external_id: "plaid_trade_exchange_rate_preserved",
      security: aapl,
      quantity: 5,
      price: 150.00,
      amount: 750.00,
      currency: "USD",
      date: Date.today,
      source: "plaid",
      exchange_rate: 0.95
    )

    assert_no_difference "investment_account.entries.count" do
      updated_entry = adapter.import_trade(
        external_id: "plaid_trade_exchange_rate_preserved",
        security: aapl,
        quantity: 10,
        price: 200.00,
        amount: 2000.00,
        currency: "USD",
        date: Date.today,
        source: "plaid"
      )

      assert_equal entry.id, updated_entry.id
      assert_equal 0.95, updated_entry.entryable.exchange_rate
    end
  end

  test "raises error when external_id collision occurs across different entryable types for transaction" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    # Create a trade with external_id "collision_test"
    adapter.import_trade(
      external_id: "collision_test",
      security: security,
      quantity: 5,
      price: 150.00,
      amount: 750.00,
      currency: "USD",
      date: Date.today,
      source: "plaid"
    )

    # Try to create a transaction with the same external_id and source
    exception = assert_raises(ArgumentError) do
      adapter.import_transaction(
        external_id: "collision_test",
        amount: 100.00,
        currency: "USD",
        date: Date.today,
        name: "Test Transaction",
        source: "plaid"
      )
    end

    assert_match(/Entry with external_id.*already exists with different entryable type/i, exception.message)
  end

  test "raises error when external_id collision occurs across different entryable types for trade" do
    investment_account = accounts(:investment)
    adapter = Account::ProviderImportAdapter.new(investment_account)
    security = securities(:aapl)

    # Create a transaction with external_id "collision_test_2"
    adapter.import_transaction(
      external_id: "collision_test_2",
      amount: 100.00,
      currency: "USD",
      date: Date.today,
      name: "Test Transaction",
      source: "plaid"
    )

    # Try to create a trade with the same external_id and source
    exception = assert_raises(ArgumentError) do
      adapter.import_trade(
        external_id: "collision_test_2",
        security: security,
        quantity: 5,
        price: 150.00,
        amount: 750.00,
        currency: "USD",
        date: Date.today,
        source: "plaid"
      )
    end

    assert_match(/Entry with external_id.*already exists with different entryable type/i, exception.message)
  end

  test "claims manual transaction when provider syncs matching transaction" do
    # Create a manual transaction (no external_id or source)
    manual_entry = @account.entries.create!(
      date: Date.today,
      amount: 42.50,
      currency: "USD",
      name: "Coffee Shop",
      entryable: Transaction.new
    )

    assert_nil manual_entry.external_id
    assert_nil manual_entry.source

    # Provider syncs a matching transaction - should claim the manual entry, not create new
    assert_no_difference "@account.entries.count" do
      entry = @adapter.import_transaction(
        external_id: "lunchflow_12345",
        amount: 42.50,
        currency: "USD",
        date: Date.today,
        name: "Coffee Shop - Lunchflow",
        source: "lunchflow"
      )

      # Should be the same entry, now claimed by the provider
      assert_equal manual_entry.id, entry.id
      assert_equal "lunchflow_12345", entry.external_id
      assert_equal "lunchflow", entry.source
      assert_equal "Coffee Shop - Lunchflow", entry.name
    end
  end

  test "never claims a part of a split entry for a matching provider transaction" do
    parent = @account.entries.create!(date: Date.today, amount: 37.50, currency: "USD", name: "Market", entryable: Transaction.new)
    parent.split!([ { name: "Groceries", amount: 25, category_id: nil }, { name: "Household", amount: 12.50, category_id: nil } ])
    household = parent.child_entries.find_by!(name: "Household")

    entry = nil
    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(external_id: "lunchflow_678", amount: 12.50, currency: "USD", date: Date.today,
                                          name: "Hardware store", source: "lunchflow")
    end

    assert_not_equal household.id, entry.id
    assert_equal [ nil, nil, "Household", parent.id ], household.reload.values_at(:external_id, :source, :name, :parent_entry_id)
  end

  test "claims CSV imported transaction when provider syncs matching transaction" do
    # Create a CSV imported transaction (has import_id but no external_id)
    import = Import.create!(
      family: @family,
      type: "TransactionImport",
      status: :complete
    )

    csv_entry = @account.entries.create!(
      date: Date.today - 1.day,
      amount: 125.00,
      currency: "USD",
      name: "Grocery Store",
      import: import,
      entryable: Transaction.new
    )

    assert_nil csv_entry.external_id
    assert_nil csv_entry.source
    assert_equal import.id, csv_entry.import_id

    # Provider syncs a matching transaction - should claim the CSV entry
    assert_no_difference "@account.entries.count" do
      entry = @adapter.import_transaction(
        external_id: "plaid_csv_match",
        amount: 125.00,
        currency: "USD",
        date: Date.today - 1.day,
        name: "Grocery Store - Plaid",
        source: "plaid"
      )

      # Should be the same entry, now claimed by the provider
      assert_equal csv_entry.id, entry.id
      assert_equal "plaid_csv_match", entry.external_id
      assert_equal "plaid", entry.source
      assert_equal import.id, entry.import_id # Should preserve the import_id
    end
  end

  test "does not claim transaction when date does not match" do
    # Create a manual transaction
    manual_entry = @account.entries.create!(
      date: Date.today - 5.days,
      amount: 50.00,
      currency: "USD",
      name: "Restaurant",
      entryable: Transaction.new
    )

    # Provider syncs similar transaction but different date - should create new entry
    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "lunchflow_different_date",
        amount: 50.00,
        currency: "USD",
        date: Date.today,
        name: "Restaurant",
        source: "lunchflow"
      )

      # Should be a different entry
      assert_not_equal manual_entry.id, entry.id
    end
  end

  test "does not claim transaction when amount does not match" do
    # Create a manual transaction
    manual_entry = @account.entries.create!(
      date: Date.today,
      amount: 50.00,
      currency: "USD",
      name: "Restaurant",
      entryable: Transaction.new
    )

    # Provider syncs similar transaction but different amount - should create new entry
    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "lunchflow_different_amount",
        amount: 51.00,
        currency: "USD",
        date: Date.today,
        name: "Restaurant",
        source: "lunchflow"
      )

      # Should be a different entry
      assert_not_equal manual_entry.id, entry.id
    end
  end

  test "does not claim transaction when currency does not match" do
    # Create a manual transaction
    manual_entry = @account.entries.create!(
      date: Date.today,
      amount: 50.00,
      currency: "EUR",
      name: "Restaurant",
      entryable: Transaction.new
    )

    # Provider syncs similar transaction but different currency - should create new entry
    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "lunchflow_different_currency",
        amount: 50.00,
        currency: "USD",
        date: Date.today,
        name: "Restaurant",
        source: "lunchflow"
      )

      # Should be a different entry
      assert_not_equal manual_entry.id, entry.id
    end
  end

  test "does not claim transaction that already has external_id from different provider" do
    # Create a transaction already synced from SimpleFin
    simplefin_entry = @adapter.import_transaction(
      external_id: "simplefin_123",
      amount: 30.00,
      currency: "USD",
      date: Date.today,
      name: "Gas Station",
      source: "simplefin"
    )

    # Provider (Lunchflow) syncs matching transaction - should create new entry, not claim SimpleFin's
    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "lunchflow_gas",
        amount: 30.00,
        currency: "USD",
        date: Date.today,
        name: "Gas Station",
        source: "lunchflow"
      )

      # Should be a different entry because SimpleFin already claimed it
      assert_not_equal simplefin_entry.id, entry.id
      assert_equal "lunchflow", entry.source
      assert_equal "simplefin", simplefin_entry.reload.source
    end
  end

  test "claims oldest matching manual transaction when multiple exist" do
    # Create multiple manual transactions with same date, amount, currency
    older_entry = @account.entries.create!(
      date: Date.today,
      amount: 20.00,
      currency: "USD",
      name: "Parking - Old",
      entryable: Transaction.new,
      created_at: 2.hours.ago
    )

    newer_entry = @account.entries.create!(
      date: Date.today,
      amount: 20.00,
      currency: "USD",
      name: "Parking - New",
      entryable: Transaction.new,
      created_at: 1.hour.ago
    )

    # Provider syncs matching transaction - should claim the oldest one
    assert_no_difference "@account.entries.count" do
      entry = @adapter.import_transaction(
        external_id: "lunchflow_parking",
        amount: 20.00,
        currency: "USD",
        date: Date.today,
        name: "Parking - Provider",
        source: "lunchflow"
      )

      # Should claim the older entry
      assert_equal older_entry.id, entry.id
      assert_equal "lunchflow_parking", entry.external_id

      # Newer entry should remain unclaimed
      assert_nil newer_entry.reload.external_id
    end
  end

  test "claims a transaction entered ahead of time when the provider books it a few days off" do
    expected_date = 2.days.ago.to_date
    scheduled_entry = travel_to(10.days.ago) { create_user_entered_transaction(date: expected_date, amount: 200, name: "Gas bill") }

    assert_no_difference "@account.entries.count" do
      entry = @adapter.import_transaction(
        external_id: "enable_banking_gas",
        amount: 200,
        currency: "USD",
        date: Date.current,
        name: "PRLV GAZ",
        source: "enable_banking"
      )

      assert_equal scheduled_entry.id, entry.id
      assert_equal "enable_banking_gas", entry.external_id
      assert_equal Date.current, entry.date, "moves to the day the provider booked it"
      assert_equal "Gas bill", entry.name, "keeps the user's own name"
    end
  end

  test "does not claim a transaction entered ahead of time outside the matching window" do
    expected_date = 10.days.ago.to_date
    scheduled_entry = travel_to(20.days.ago) { create_user_entered_transaction(date: expected_date, amount: 200, name: "Gas bill") }

    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "enable_banking_gas_late",
        amount: 200,
        currency: "USD",
        date: Date.current,
        name: "PRLV GAZ",
        source: "enable_banking"
      )

      assert_not_equal scheduled_entry.id, entry.id
    end
  end

  test "a pending claim of a transaction entered ahead of time reconciles with its booked version" do
    expected_date = Date.current
    scheduled_entry = travel_to(10.days.ago) { create_user_entered_transaction(date: expected_date, amount: 200, name: "Gas bill") }

    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_gas_pending",
      amount: 200,
      currency: "USD",
      date: expected_date - 1.day,
      name: "PRLV GAZ",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    assert_equal scheduled_entry.id, pending_entry.id
    assert pending_entry.transaction.pending?

    assert_no_difference "@account.entries.count" do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_gas_posted",
        amount: 200,
        currency: "USD",
        date: expected_date,
        name: "PRLV GAZ",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      assert_equal scheduled_entry.id, posted_entry.id
      assert_not posted_entry.transaction.pending?
    end
  end

  test "a posted transaction claims a receipt entry a few days earlier" do
    receipt = create_receipt_entry(date: Date.current - 2.days, amount: 61.37)

    assert_no_difference "@account.entries.count" do
      entry = @adapter.import_transaction(
        external_id: "simplefin_receipt_posted", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
      )

      assert_equal receipt.id, entry.id
      assert_equal "simplefin_receipt_posted", entry.external_id
      assert_equal "Corner Grocer", entry.name
      assert entry.transaction.from_receipt?
    end
  end

  test "a posted transaction that claims a receipt keeps the receipt's date" do
    receipt = create_receipt_entry(date: Date.current - 2.days, amount: 61.37)

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_dated", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_equal receipt.id, entry.id
    assert_equal Date.current - 2.days, entry.reload.date
  end

  test "a posted transaction does not claim a receipt the user excluded" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    receipt.update!(excluded: true)

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_excluded", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
  end

  test "a bank charge does not claim a receipt paid in cash" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    attach_receipt(receipt, payment_method: "cash")

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_cash", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD OTHER SHOP", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
  end

  test "a bank charge does not claim a receipt paid partly in cash" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    attach_receipt(receipt, payment_method: "mixed")

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_mixed", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD OTHER SHOP", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
  end

  test "a same-day statement row does not merge into a receipt paid partly in cash" do
    receipt = create_receipt_entry(date: Date.current, amount: 61.37)
    attach_receipt(receipt, payment_method: "mixed")

    assert_nil @adapter.find_duplicate_transaction(date: Date.current, amount: 61.37, currency: "USD")
  end

  test "a same-day statement row merges into a receipt paid by card" do
    receipt = create_receipt_entry(date: Date.current, amount: 61.37)
    attach_receipt(receipt, payment_method: "card")

    assert_equal receipt, @adapter.find_duplicate_transaction(date: Date.current, amount: 61.37, currency: "USD")
  end

  test "a bank charge does not claim a receipt flagged with a reason the scan won't match on" do
    %w[missing_date incomplete_reading].each do |reason|
      receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
      attach_receipt(receipt, status: "needs_review", review_reasons: [ { "reason" => reason } ])

      entry = @adapter.import_transaction(
        external_id: "simplefin_flagged_#{reason}", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD OTHER SHOP", source: "simplefin"
      )

      assert_not_equal receipt.id, entry.id, reason
      receipt.destroy!
    end
  end

  test "a bank charge claims a flagged receipt once the user edited it, or one flagged for another reason" do
    reviewed = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    attach_receipt(reviewed, status: "needs_review", review_reasons: [ { "reason" => "missing_date" } ])
    reviewed.update!(user_modified: true)
    mismatched = create_receipt_entry(date: Date.current - 1.day, amount: 12.5)
    attach_receipt(mismatched, status: "needs_review", review_reasons: [ { "reason" => "items_total_mismatch" } ])

    assert_equal reviewed.id, @adapter.import_transaction(
      external_id: "simplefin_reviewed", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    ).id
    assert_equal mismatched.id, @adapter.import_transaction(
      external_id: "simplefin_items_mismatch", amount: 12.5, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    ).id
  end

  test "a zero amount booking does not claim a receipt that was never read" do
    failed = @account.entries.create!(
      date: Date.current, amount: 0, currency: "USD", name: "Processing receipt…",
      entryable: Transaction.new
    )
    attach_receipt(failed, status: "needs_review")

    entry = @adapter.import_transaction(
      external_id: "simplefin_zero_hold", amount: 0, currency: "USD",
      date: Date.current, name: "CARD HOLD", source: "simplefin"
    )

    assert_not_equal failed.id, entry.id
  end

  test "a receipt still being read is not claimed as an upcoming payment" do
    placeholder = @account.entries.create!(
      date: Date.current + 1.day, amount: 61.37, currency: "USD", name: "Processing receipt…",
      entryable: Transaction.new
    )
    attach_receipt(placeholder, status: "processing")

    entry = @adapter.import_transaction(
      external_id: "simplefin_upcoming", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD HOLD", source: "simplefin"
    )

    assert_not_equal placeholder.id, entry.id
  end

  test "a receipt another import claimed meanwhile is not claimed again" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    stale = Entry.find(receipt.id)
    receipt.update_columns(external_id: "simplefin_first", source: "simplefin")
    Account::ProviderImportAdapter::ReceiptClaim.any_instance.stubs(:find_receipt_transaction).returns(stale)

    entry = @adapter.import_transaction(
      external_id: "simplefin_second", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
    assert_equal "simplefin_first", receipt.reload.external_id
  end

  test "a receipt that became a transfer after it was found is not claimed" do
    receipt = create_receipt_entry(date: Date.current - 2.days, amount: 61.37)
    stale = Entry.find(receipt.id)
    receipt.transaction.update!(kind: "funds_movement")
    Account::ProviderImportAdapter::ReceiptClaim.any_instance.stubs(:find_receipt_transaction).returns(stale)

    entry = @adapter.import_transaction(
      external_id: "simplefin_after_transfer", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
    assert_nil receipt.reload.external_id
    assert_equal "funds_movement", receipt.transaction.kind
  end

  test "a receipt dated ahead is not claimed as an upcoming payment" do
    receipt = create_receipt_entry(date: Date.current + 2.days, amount: 61.37)
    attach_receipt(receipt, status: "needs_review")

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_ahead", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_equal receipt.id, entry.id
    assert_equal Date.current + 2.days, entry.reload.date
  end

  test "a same-day bank charge does not merge into a receipt paid in cash" do
    receipt = create_receipt_entry(date: Date.current, amount: 61.37)
    attach_receipt(receipt, payment_method: "cash")

    entry = @adapter.import_transaction(
      external_id: "simplefin_cash_same_day", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD OTHER SHOP", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
  end

  test "the account is locked before receipts are looked up, as a finishing scan locks it" do
    create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      @adapter.import_transaction(
        external_id: "simplefin_receipt_locked_account", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
      )
    end

    account_lock = queries.index { _1.match?(/FROM "accounts".*FOR UPDATE/m) }
    receipt_lookup = queries.index { _1.start_with?('SELECT "entries".') && _1.include?('"entries"."entryable_id" IN (SELECT "purchases"."transaction_id"') }
    assert account_lock, "the import should lock the account row"
    assert receipt_lookup, "the import should look for a receipt"
    assert_operator account_lock, :<, receipt_lookup
  end

  test "an account no receipt was scanned for imports without the account lock or a receipt lookup" do
    account = accounts(:credit_card)
    assert_not account.receipt_scans.exists?

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      Account::ProviderImportAdapter.new(account).import_transaction(
        external_id: "simplefin_no_scans", amount: 61.37, currency: account.currency,
        date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
      )
    end

    assert_not queries.any? { _1.match?(/FROM "accounts".*FOR UPDATE/m) }, "the account should not be locked"
    assert_not queries.any? { _1.include?("document_kind") }, "no receipt should be looked up"
    assert_not queries.any? { _1.include?("purchases") }, "no other match should leave receipts out"
  end

  test "a receipt's transaction is locked before its entry, the order a split takes them in" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      @adapter.import_transaction(
        external_id: "simplefin_receipt_lock_order", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
      )
    end

    transaction_lock = queries.index { _1.match?(/FROM "transactions".*FOR UPDATE/m) }
    entry_lock = queries.index { _1.match?(/FROM "entries".*FOR UPDATE/m) }
    assert transaction_lock, "the claim should lock the receipt's transaction"
    assert entry_lock, "the claim should lock the receipt's entry"
    assert_operator transaction_lock, :<, entry_lock
    assert receipt.reload.transaction.pending?
  end

  test "a booking settles the hold that claimed a receipt rather than claiming another receipt of the same amount" do
    held = create_receipt_entry(date: Date.current - 2.days, amount: 61.37)
    @adapter.import_transaction(external_id: "simplefin_hold", amount: 61.37, currency: "USD", date: Date.current - 2.days,
                                name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } })
    assert_equal "simplefin_hold", held.reload.external_id
    other = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)

    entry = @adapter.import_transaction(external_id: "simplefin_booked", amount: 61.37, currency: "USD", date: Date.current,
                                        name: "CARD CORNER GROCER", source: "simplefin")

    assert_equal held.id, entry.id
    assert_equal "simplefin_booked", held.reload.external_id
    assert_not held.transaction.pending?
    assert_nil other.reload.external_id
  end

  test "refreshing a bank entry keeps a receipt written to it after its transaction was loaded" do
    entry = @adapter.import_transaction(external_id: "simplefin_refresh", amount: 61.37, currency: "USD", date: Date.current,
                                        name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "memo" => "a" } })
    written = false
    callback = lambda do |*, payload|
      next if written || !payload[:sql].match?(/\ASELECT "transactions"\.\* FROM "transactions" WHERE "transactions"\."id"/)

      written = true
      attach_receipt(Transaction.find(entry.entryable_id))
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      @adapter.import_transaction(external_id: "simplefin_refresh", amount: 61.37, currency: "USD", date: Date.current,
                                  name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "memo" => "b" } })
    end

    assert written
    assert entry.transaction.reload.from_receipt?
    assert_equal "b", entry.transaction.extra.dig("simplefin", "memo")
  end

  test "a bank charge does not claim an invoice, which the scan doesn't match either" do
    invoice = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    attach_receipt(invoice, document_kind: "invoice")

    entry = @adapter.import_transaction(
      external_id: "simplefin_invoice", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_not_equal invoice.id, entry.id
    assert_nil invoice.reload.external_id
  end

  test "a statement row does not merge into a receipt only partly read, until the user edited it" do
    receipt = create_receipt_entry(date: Date.current, amount: 61.37)
    attach_receipt(receipt, status: "needs_review", review_reasons: [ { "reason" => "incomplete_reading" } ])

    assert_nil @adapter.find_duplicate_transaction(date: Date.current, amount: 61.37, currency: "USD", include_provider_entries: true)

    receipt.mark_user_modified!

    assert_equal receipt, @adapter.find_duplicate_transaction(date: Date.current, amount: 61.37, currency: "USD", include_provider_entries: true)
  end

  test "a transfer does not settle a hold that claimed a receipt" do
    held = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    @adapter.import_transaction(external_id: "up_hold", amount: 61.37, currency: "USD", date: Date.current - 1.day,
                                name: "CORNER GROCER", source: "up", extra: { "up" => { "pending" => true } })
    assert_equal "up_hold", held.reload.external_id

    entry = @adapter.import_transaction(external_id: "up_transfer", amount: 61.37, currency: "USD", date: Date.current,
                                        name: "Transfer to Savings", source: "up", kind: "funds_movement")

    assert_not_equal held.id, entry.id
    held.reload
    assert_equal "up_hold", held.external_id
    assert held.transaction.pending?
    assert_equal "standard", held.transaction.kind
  end

  test "a transfer does not settle a hold a receipt was written to after the hold was found" do
    hold = @account.entries.create!(
      date: Date.current - 1.day, amount: 61.37, currency: "USD", name: "CORNER GROCER",
      external_id: "up_hold_scanned", source: "up", entryable: Transaction.new(extra: { "up" => { "pending" => true } })
    )
    found = Entry.find(hold.id)
    attach_receipt(Transaction.find(hold.entryable_id))
    @adapter.stubs(:find_pending_transaction).returns(found)

    entry = @adapter.import_transaction(external_id: "up_transfer_scanned", amount: 61.37, currency: "USD", date: Date.current,
                                        name: "Transfer to Savings", source: "up", kind: "funds_movement")

    assert_not_equal hold.id, entry.id
    hold.reload
    assert_equal "up_hold_scanned", hold.external_id
    assert hold.transaction.pending?
    assert hold.transaction.from_receipt?
    assert_equal "standard", hold.transaction.kind
  end

  test "a booking settles a receipt hold dated at either edge of the receipt window" do
    window = ReceiptScan::MATCH_DATE_WINDOW
    booking_date = Date.current - window.days
    pending_window = 8
    {
      "earliest" => [ booking_date - (pending_window + window).days, booking_date - pending_window.days ],
      "latest" => [ booking_date + window.days, booking_date ]
    }.each do |edge, (receipt_date, hold_date)|
      held = create_receipt_entry(date: receipt_date, amount: 61.37)
      @adapter.import_transaction(external_id: "simplefin_hold_#{edge}", amount: 61.37, currency: "USD", date: hold_date,
                                  name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } })
      assert_equal "simplefin_hold_#{edge}", held.reload.external_id, "the #{edge} receipt should be claimed by its hold"
      other = create_receipt_entry(date: booking_date, amount: 61.37)

      entry = @adapter.import_transaction(external_id: "simplefin_booked_#{edge}", amount: 61.37, currency: "USD", date: booking_date,
                                          name: "CARD CORNER GROCER", source: "simplefin")

      assert_equal held.id, entry.id, "the booking should settle the #{edge} receipt's hold"
      assert_not held.reload.transaction.pending?
      assert_nil other.reload.external_id
      other.destroy!
    end
  end

  test "a booking linked to its pending keeps a receipt written to the pending after it was loaded" do
    pending = @account.entries.create!(
      date: Date.current - 1.day, amount: 61.37, currency: "USD", name: "CORNER GROCER",
      external_id: "plaid_pending_receipt", source: "plaid",
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    written = false
    callback = lambda do |*, payload|
      next if written || !payload[:sql].match?(/\ASELECT "transactions"\.\* FROM "transactions" WHERE "transactions"\."id"/)

      written = true
      attach_receipt(Transaction.find(pending.entryable_id))
    end

    entry = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      @adapter.import_transaction(external_id: "plaid_posted_receipt", amount: 61.37, currency: "USD", date: Date.current,
                                  name: "CORNER GROCER", source: "plaid", pending_transaction_id: "plaid_pending_receipt",
                                  extra: { "plaid" => { "pending" => false } })
    end

    assert written
    assert_equal pending.id, entry.id
    assert entry.transaction.reload.from_receipt?
    assert_not entry.transaction.pending?
  end

  test "a booking under a new id settles a receipt hold the stale-pending cleanup excluded" do
    held = create_receipt_entry(date: Date.current - 14.days, amount: 61.37)
    @adapter.import_transaction(external_id: "eb_hold", amount: 61.37, currency: "USD", date: Date.current - 14.days,
                                name: "CORNER GROCER", source: "enable_banking", extra: { "enable_banking" => { "pending" => true } })
    Entry.auto_exclude_stale_pending(account: @account, mark: true)
    assert held.reload.auto_excluded_pending?

    entry = @adapter.import_transaction(external_id: "eb_booked", amount: 61.37, currency: "USD", date: Date.current - 5.days,
                                        name: "CORNER GROCER", source: "enable_banking", extra: { "enable_banking" => { "pending" => false } })

    assert_equal held.id, entry.id
    held.reload
    assert_equal "eb_booked", held.external_id
    assert_not held.excluded?
    assert_not held.transaction.pending?
    assert_not held.transaction.extra.key?(Entry::AUTO_EXCLUDED_PENDING_KEY)
  end

  test "a booking under a new id does not settle a receipt hold the user excluded" do
    held = create_receipt_entry(date: Date.current - 2.days, amount: 61.37)
    @adapter.import_transaction(external_id: "eb_hold", amount: 61.37, currency: "USD", date: Date.current - 2.days,
                                name: "CORNER GROCER", source: "enable_banking", extra: { "enable_banking" => { "pending" => true } })
    held.reload.update!(excluded: true)

    entry = @adapter.import_transaction(external_id: "eb_booked", amount: 61.37, currency: "USD", date: Date.current,
                                        name: "CORNER GROCER", source: "enable_banking", extra: { "enable_banking" => { "pending" => false } })

    assert_not_equal held.id, entry.id
    assert held.reload.excluded?
  end

  test "SimpleFIN's booking under the hold's id restores a receipt the stale-pending cleanup excluded" do
    held = create_receipt_entry(date: Date.current - 14.days, amount: 61.37)
    @adapter.import_transaction(external_id: "simplefin_hold", amount: 61.37, currency: "USD", date: Date.current - 14.days,
                                name: "CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } })
    Entry.auto_exclude_stale_pending(account: @account)
    assert held.reload.excluded?

    @adapter.import_transaction(external_id: "simplefin_hold", amount: 61.37, currency: "USD", date: Date.current - 12.days,
                                name: "CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } })

    held.reload
    assert_not held.excluded?
    assert_not held.transaction.pending?
  end

  test "a transfer of the same amount does not claim a receipt" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)

    entry = @adapter.import_transaction(
      external_id: "up_round_up", amount: 61.37, currency: "USD",
      date: Date.current, name: "Transfer to Savings", source: "up", kind: "funds_movement"
    )

    assert_not_equal receipt.id, entry.id
    assert_equal "funds_movement", entry.transaction.kind
    receipt.reload
    assert_nil receipt.external_id
    assert_equal "standard", receipt.transaction.kind
  end

  test "an internal movement of the same amount does not claim a receipt" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)

    entry = @adapter.import_transaction(
      external_id: "simplefin_sweep", amount: 61.37, currency: "USD",
      date: Date.current, name: "Sweep", source: "simplefin", investment_activity_label: "Sweep Out"
    )

    assert_not_equal receipt.id, entry.id
    assert_nil receipt.reload.external_id
  end

  test "a receipt deleted after it was picked is not claimed" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    stale = Entry.find(receipt.id)
    receipt.destroy!
    Account::ProviderImportAdapter::ReceiptClaim.any_instance.stubs(:find_receipt_transaction).returns(stale)

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_deleted", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert entry.persisted?
    assert_equal "simplefin_receipt_deleted", entry.external_id
    assert_not_equal stale.id, entry.id
  end

  test "a receipt that changed after it was picked is not claimed" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    stale = Entry.find(receipt.id)
    receipt.update_columns(amount: 99.99)
    Account::ProviderImportAdapter::ReceiptClaim.any_instance.stubs(:find_receipt_transaction).returns(stale)

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_changed", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
  end

  test "a same-day booking does not take an excluded receipt as a duplicate" do
    receipt = create_receipt_entry(date: Date.current, amount: 61.37)
    receipt.update!(excluded: true)

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_excluded_same_day", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
    assert_nil receipt.reload.external_id
  end

  test "a receipt moved out of the date window after it was picked is not claimed" do
    receipt = create_receipt_entry(date: Date.current - 1.day, amount: 61.37)
    stale = Entry.find(receipt.id)
    receipt.update_columns(date: Date.current - 30.days)
    Account::ProviderImportAdapter::ReceiptClaim.any_instance.stubs(:find_receipt_transaction).returns(stale)

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_moved", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
    )

    assert_not_equal receipt.id, entry.id
    assert_nil receipt.reload.external_id
  end

  test "a claimed receipt keeps its date when nothing locked it, on later syncs too" do
    receipt = @account.entries.create!(
      date: Date.current - 2.days, amount: 61.37, currency: "USD", name: "Corner Grocer",
      entryable: Transaction.new
    )
    attach_receipt(receipt)
    assert_not receipt.locked?(:date)

    2.times do
      entry = @adapter.import_transaction(
        external_id: "simplefin_receipt_unlocked", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
      )

      assert_equal receipt.id, entry.id
      assert_equal Date.current - 2.days, entry.reload.date
    end
  end

  test "a booking claiming an import-locked receipt only links it" do
    receipt = @account.entries.create!(
      date: Date.current - 1.day, amount: 61.37, currency: "USD", name: "Corner Grocer", import_locked: true,
      entryable: Transaction.new
    )
    attach_receipt(receipt)

    entry = @adapter.import_transaction(
      external_id: "simplefin_receipt_import_locked", amount: 61.37, currency: "USD",
      date: Date.current, name: "CARD CORNER GROCER", source: "simplefin", notes: "card 1234",
      extra: { "simplefin" => { "memo" => "card" } }
    )

    assert_equal receipt.id, entry.id
    receipt.reload
    assert_equal "simplefin_receipt_import_locked", receipt.external_id
    assert_equal "Corner Grocer", receipt.name
    assert_equal Date.current - 1.day, receipt.date
    assert_nil receipt.notes
    assert_equal({}, receipt.transaction.extra)
  end

  test "a pending claim of an import-locked receipt is booked onto it under a new id" do
    receipt = @account.entries.create!(
      date: Date.current - 3.days, amount: 61.37, currency: "USD", name: "Corner Grocer", import_locked: true,
      entryable: Transaction.new
    )
    attach_receipt(receipt)

    pending = @adapter.import_transaction(
      external_id: "simplefin_locked_pending", amount: 61.37, currency: "USD", date: Date.current - 2.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true, "memo" => "card" } }
    )
    assert_equal receipt.id, pending.id
    assert_equal({ "simplefin" => { "pending" => true } }, receipt.reload.transaction.extra)

    assert_no_difference "@account.entries.count" do
      booked = @adapter.import_transaction(
        external_id: "simplefin_locked_booked", amount: 61.37, currency: "USD", date: Date.current,
        name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
      )

      assert_equal receipt.id, booked.id
      assert_not booked.reload.transaction.pending?
    end
  end

  test "a pending claim of an import-locked receipt is booked under the same id" do
    receipt = @account.entries.create!(
      date: Date.current - 3.days, amount: 61.37, currency: "USD", name: "Corner Grocer", import_locked: true,
      entryable: Transaction.new
    )
    attach_receipt(receipt)
    @adapter.import_transaction(
      external_id: "simplefin_locked_same_id", amount: 61.37, currency: "USD", date: Date.current - 2.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    assert receipt.reload.transaction.pending?

    @adapter.import_transaction(
      external_id: "simplefin_locked_same_id", amount: 61.37, currency: "USD", date: Date.current,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
    )

    receipt.reload
    assert_not receipt.transaction.pending?
    assert_equal "Corner Grocer", receipt.name
  end

  test "a booking under a new id finds the pending that claimed a receipt dated before its window" do
    receipt = create_receipt_entry(date: Date.current - 9.days, amount: 61.37)
    pending = @adapter.import_transaction(
      external_id: "simplefin_early_receipt_pending", amount: 61.37, currency: "USD", date: Date.current - 6.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    assert_equal receipt.id, pending.id

    assert_no_difference "@account.entries.count" do
      booked = @adapter.import_transaction(
        external_id: "simplefin_early_receipt_booked", amount: 61.37, currency: "USD", date: Date.current,
        name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
      )

      assert_equal receipt.id, booked.id
      assert_not booked.reload.transaction.pending?
    end
  end

  test "a booking under a new id finds the pending that claimed a receipt dated after the booking" do
    receipt = create_receipt_entry(date: Date.current - 2.days, amount: 61.37)
    pending = @adapter.import_transaction(
      external_id: "simplefin_late_receipt_pending", amount: 61.37, currency: "USD", date: Date.current - 5.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    assert_equal receipt.id, pending.id

    assert_no_difference "@account.entries.count" do
      booked = @adapter.import_transaction(
        external_id: "simplefin_late_receipt_booked", amount: 61.37, currency: "USD", date: Date.current - 3.days,
        name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
      )

      assert_equal receipt.id, booked.id
      assert_not booked.reload.transaction.pending?
    end
  end

  test "a statement import row finds a receipt entry within its window" do
    receipt = create_receipt_entry(date: Date.current - 3.days, amount: 61.37)

    found = @adapter.find_duplicate_transaction(
      date: Date.current, amount: 61.37, currency: "USD",
      date_window: PdfImport::RECONCILIATION_DATE_WINDOW, include_provider_entries: true
    )

    assert_equal receipt, found
  end

  test "a same-day transaction does not claim a receipt still being processed" do
    placeholder = @account.entries.create!(
      date: Date.current, amount: 61.37, currency: "USD", name: "Processing receipt…",
      entryable: Transaction.new
    )
    attach_receipt(placeholder, status: "processing")

    assert_difference "@account.entries.count", 1 do
      @adapter.import_transaction(
        external_id: "plaid_card_check", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD VERIFICATION", source: "plaid"
      )
    end

    assert_nil placeholder.reload.external_id
  end

  test "a receipt entry outside the window is not claimed" do
    create_receipt_entry(date: Date.current - 4.days, amount: 61.37)

    assert_difference "@account.entries.count", 1 do
      @adapter.import_transaction(
        external_id: "simplefin_receipt_far", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD CORNER GROCER", source: "simplefin"
      )
    end
  end

  test "a manual entry that is not a receipt still needs the exact date" do
    @account.entries.create!(date: Date.current - 2.days, amount: 61.37, currency: "USD", name: "Manual", entryable: Transaction.new)

    assert_difference "@account.entries.count", 1 do
      @adapter.import_transaction(
        external_id: "simplefin_manual_far", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD", source: "simplefin"
      )
    end
  end

  test "a split receipt claimed while pending stops being pending when booked under the same id" do
    receipt = create_receipt_entry(date: Date.current - 3.days, amount: 61.37)
    receipt.split!([ { name: "Food", amount: 41.37, category_id: nil }, { name: "Home", amount: 20, category_id: nil } ])
    pending = @adapter.import_transaction(
      external_id: "simplefin_same_id", amount: 61.37, currency: "USD", date: Date.current - 2.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    assert_equal receipt.id, pending.id
    assert pending.reload.transaction.pending?

    booked = @adapter.import_transaction(
      external_id: "simplefin_same_id", amount: 61.37, currency: "USD", date: Date.current,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
    )

    assert_equal receipt.id, booked.id
    assert_not booked.reload.transaction.pending?
    assert booked.excluded?
    assert_equal 2, booked.child_entries.count
  end

  test "a split receipt claimed while pending reconciles with its booked version" do
    receipt = create_receipt_entry(date: Date.current - 3.days, amount: 61.37)
    receipt.split!([ { name: "Food", amount: 41.37, category_id: nil }, { name: "Home", amount: 20, category_id: nil } ])

    pending = @adapter.import_transaction(
      external_id: "simplefin_receipt_pending", amount: 61.37, currency: "USD",
      date: Date.current - 2.days, name: "CARD CORNER GROCER", source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )
    assert_equal receipt.id, pending.id
    assert pending.reload.transaction.pending?

    assert_no_difference "@account.entries.count" do
      posted = @adapter.import_transaction(
        external_id: "simplefin_receipt_booked", amount: 61.37, currency: "USD",
        date: Date.current, name: "CARD CORNER GROCER", source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      assert_equal receipt.id, posted.id
      assert_not posted.transaction.pending?
      assert_equal 2, posted.child_entries.count
      assert posted.excluded?
    end
  end

  test "the parts of a split receipt are pending while the claim is, and count once booked under the same id" do
    receipt = create_receipt_entry(date: Date.current - 3.days, amount: 61.37)
    parts = receipt.split!([ { name: "Food", amount: 41.37, category_id: nil }, { name: "Home", amount: 20, category_id: nil } ])

    @adapter.import_transaction(
      external_id: "simplefin_parts_same_id", amount: 61.37, currency: "USD", date: Date.current - 2.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )

    assert parts.all? { _1.transaction.reload.pending? }
    assert_empty Transaction.excluding_pending.where(id: parts.map(&:entryable_id))

    @adapter.import_transaction(
      external_id: "simplefin_parts_same_id", amount: 61.37, currency: "USD", date: Date.current,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
    )

    assert parts.none? { _1.transaction.reload.pending? }
    assert_equal 2, Transaction.excluding_pending.where(id: parts.map(&:entryable_id)).count
  end

  test "the parts of a split receipt count once its pending claim is booked under a new id" do
    receipt = create_receipt_entry(date: Date.current - 3.days, amount: 61.37)
    parts = receipt.split!([ { name: "Food", amount: 41.37, category_id: nil }, { name: "Home", amount: 20, category_id: nil } ])

    @adapter.import_transaction(
      external_id: "simplefin_parts_pending", amount: 61.37, currency: "USD", date: Date.current - 2.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    assert parts.all? { _1.transaction.reload.pending? }

    @adapter.import_transaction(
      external_id: "simplefin_parts_booked", amount: 61.37, currency: "USD", date: Date.current,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
    )

    assert parts.none? { _1.transaction.reload.pending? }
    assert parts.none? { _1.reload.excluded? }
  end

  test "parts the stale-pending cleanup excluded count again once their receipt's claim is booked" do
    receipt = create_receipt_entry(date: Date.current - 12.days, amount: 61.37)
    parts = receipt.split!([ { name: "Food", amount: 41.37, category_id: nil }, { name: "Home", amount: 20, category_id: nil } ])
    @adapter.import_transaction(
      external_id: "simplefin_parts_stale", amount: 61.37, currency: "USD", date: Date.current - 10.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    Entry.auto_exclude_stale_pending(account: @account, mark: true)
    assert parts.all? { _1.reload.excluded? }

    @adapter.import_transaction(
      external_id: "simplefin_parts_stale_booked", amount: 61.37, currency: "USD", date: Date.current - 5.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
    )

    assert parts.none? { _1.reload.excluded? }
    assert parts.none? { _1.transaction.reload.pending? }
  end

  test "parts excluded by a cleanup that marks nothing, as SimpleFIN's, count again once their receipt's claim is booked" do
    receipt = create_receipt_entry(date: Date.current - 12.days, amount: 61.37)
    parts = receipt.split!([ { name: "Food", amount: 41.37, category_id: nil }, { name: "Home", amount: 20, category_id: nil } ])
    @adapter.import_transaction(
      external_id: "simplefin_parts_unmarked", amount: 61.37, currency: "USD", date: Date.current - 10.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    plain = @account.entries.create!(
      date: Date.current - 20.days, amount: 5, currency: "USD", name: "Old hold", external_id: "simplefin_old_hold", source: "simplefin",
      entryable: Transaction.new(extra: { "simplefin" => { "pending" => true } })
    )
    Entry.auto_exclude_stale_pending(account: @account)
    assert parts.all? { _1.reload.excluded? }
    assert plain.reload.excluded?
    assert_not plain.auto_excluded_pending?, "only split parts are marked when the caller doesn't ask"

    @adapter.import_transaction(
      external_id: "simplefin_parts_unmarked_booked", amount: 61.37, currency: "USD", date: Date.current - 5.days,
      name: "CARD CORNER GROCER", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
    )

    assert parts.none? { _1.reload.excluded? }
    assert parts.none? { _1.transaction.reload.pending? }
  end

  # ============================================================================
  # Pending→Posted Transaction Reconciliation Tests
  # ============================================================================

  test "reconciles pending transaction when posted version arrives with different external_id" do
    # Simulate SimpleFIN giving different IDs for pending vs posted transactions
    # First, import a pending transaction
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_pending_abc",
      amount: 99.99,
      currency: "USD",
      date: Date.today - 2.days,
      name: "Coffee Shop",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    assert pending_entry.transaction.pending?, "Entry should be marked pending"
    original_id = pending_entry.id

    # Now import the posted version with a DIFFERENT external_id
    # This should claim the pending entry, not create a duplicate
    assert_no_difference "@account.entries.count" do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_posted_xyz",
        amount: 99.99,
        currency: "USD",
        date: Date.today,
        name: "Coffee Shop - Posted",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      # Should be the same entry, now with updated external_id
      assert_equal original_id, posted_entry.id
      assert_equal "simplefin_posted_xyz", posted_entry.external_id
      assert_not posted_entry.transaction.pending?, "Entry should no longer be pending"
    end
  end

  test "clears pending flag, preserves pending date, and records old external_id when claiming pending entry with nil extra" do
    # Enable Banking booked transactions often have nil extra (no FX, no MCC).
    # The deep_merge path is skipped, so we must clear the pending flag explicitly.
    pending_date = Date.today - 2.days
    pending_entry = @adapter.import_transaction(
      external_id: "eb_pending_nil_extra",
      amount: 42.00,
      currency: "EUR",
      date: pending_date,
      name: "Supermarket",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )

    assert pending_entry.transaction.pending?, "should be pending before claim"

    assert_no_difference "@account.entries.count" do
      posted_entry = @adapter.import_transaction(
        external_id: "eb_booked_nil_extra",
        amount: 42.00,
        currency: "EUR",
        date: Date.today,   # booked date is later than pending date
        name: "Supermarket Posted",
        source: "enable_banking",
        extra: nil  # typical for simple Enable Banking booked transactions
      )

      assert_equal pending_entry.id, posted_entry.id, "should claim the pending entry"
      assert_equal "eb_booked_nil_extra", posted_entry.external_id

      posted_entry.reload

      # Pending flag must be cleared so the entry no longer shows a pending badge
      assert_not posted_entry.transaction.pending?, "pending flag should be cleared after claim"

      # Date must be the original pending date, not the later booked date
      assert_equal pending_date, posted_entry.date, "pending date should be preserved, not overwritten with booked date"

      # Old pending external_id must be stored so the sync engine can skip re-importing it
      claimed_ids = posted_entry.transaction.extra&.dig("auto_claimed_pending_ids") || []
      assert_includes claimed_ids, "eb_pending_nil_extra",
        "auto_claimed_pending_ids should record the old pending external_id"
    end
  end

  test "preserves pending date on subsequent syncs after auto-claim" do
    # On the first sync the pending date is captured from the pending match.
    # On subsequent syncs the entry already exists (found by booked external_id),
    # so pending_match is nil. auto_claimed_pending_ids signals the prior claim
    # and the stored date must not be overwritten with the booked date.
    pending_date = Date.today - 3.days
    booked_date  = Date.today

    @adapter.import_transaction(
      external_id: "eb_pending_subseq",
      amount: 75.00,
      currency: "EUR",
      date: pending_date,
      name: "Coffee Shop",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )

    # First sync: claim the pending entry
    @adapter.import_transaction(
      external_id: "eb_booked_subseq",
      amount: 75.00,
      currency: "EUR",
      date: booked_date,
      name: "Coffee Shop Posted",
      source: "enable_banking",
      extra: nil
    )

    # Simulate a subsequent sync: same booked transaction arrives again
    assert_no_difference "@account.entries.count" do
      re_synced = @adapter.import_transaction(
        external_id: "eb_booked_subseq",
        amount: 75.00,
        currency: "EUR",
        date: booked_date,
        name: "Coffee Shop Posted",
        source: "enable_banking",
        extra: nil
      )

      re_synced.reload
      assert_equal pending_date, re_synced.date,
        "pending date must be preserved on subsequent syncs, not overwritten with booked date"
    end
  end

  test "does not reconcile when posted transaction has same external_id as pending" do
    # When external_id matches, normal dedup should handle it
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_same_id",
      amount: 50.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Gas Station",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Import posted version with SAME external_id
    assert_no_difference "@account.entries.count" do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_same_id",
        amount: 50.00,
        currency: "USD",
        date: Date.today,
        name: "Gas Station - Posted",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      assert_equal pending_entry.id, posted_entry.id
      assert_not posted_entry.transaction.pending?
    end
  end

  test "fuzzy amount match creates suggestion instead of auto-claiming" do
    # Import pending transaction (pre-tip authorization)
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_pending_amount_test",
      amount: 100.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Restaurant",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Import posted with tip added - should NOT auto-claim, but should store suggestion
    # Fuzzy matches now create suggestions for user review instead of auto-reconciling
    assert_difference "@account.entries.count", 1 do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_posted_amount_test",
        amount: 105.00, # 5% tip added - within 25% tolerance
        currency: "USD",
        date: Date.today,
        name: "Restaurant",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      # Should be a NEW entry (not claimed)
      assert_not_equal pending_entry.id, posted_entry.id
      assert_equal "simplefin_posted_amount_test", posted_entry.external_id

      # The PENDING entry should now have a potential_posted_match suggestion
      pending_entry.reload
      assert pending_entry.transaction.has_potential_duplicate?
      assert_equal posted_entry.id, pending_entry.transaction.potential_duplicate_entry.id
    end
  end

  test "a split pending entry is not suggested as a duplicate of a booking with a tip" do
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_pending_split", amount: 100.00, currency: "USD", date: Date.today - 1.day,
      name: "Restaurant", source: "simplefin", extra: { "simplefin" => { "pending" => true } }
    )
    pending_entry.split!([ { name: "Food", amount: 80, category_id: nil }, { name: "Drinks", amount: 20, category_id: nil } ])

    @adapter.import_transaction(
      external_id: "simplefin_posted_split", amount: 105.00, currency: "USD", date: Date.today,
      name: "Restaurant", source: "simplefin", extra: { "simplefin" => { "pending" => false } }
    )

    assert_not pending_entry.reload.transaction.has_potential_duplicate?
  end

  test "does not reconcile pending when amount difference exceeds tolerance" do
    # Import pending transaction
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_pending_big_diff",
      amount: 50.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Store",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Import posted with amount >25% different - should NOT match
    # $100 posted / 1.25 = $80 minimum pending, but pending is only $50
    assert_difference "@account.entries.count", 1 do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_posted_big_diff",
        amount: 100.00, # 100% increase - way outside 25% tolerance
        currency: "USD",
        date: Date.today,
        name: "Store",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      assert_not_equal pending_entry.id, posted_entry.id
    end
  end

  test "does not reconcile pending when date is outside window" do
    # Import pending transaction
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_pending_date_test",
      amount: 25.00,
      currency: "USD",
      date: Date.today - 15.days, # 15 days ago
      name: "Subscription",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Import posted with date outside 7-day window - should NOT match
    assert_difference "@account.entries.count", 1 do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_posted_date_test",
        amount: 25.00,
        currency: "USD",
        date: Date.today,
        name: "Subscription",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      assert_not_equal pending_entry.id, posted_entry.id
    end
  end

  test "reconciles pending within 7 day window" do
    # Import pending transaction
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_pending_window_test",
      amount: 75.00,
      currency: "USD",
      date: Date.today - 5.days,
      name: "Online Order",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Import posted within 7-day window - should match
    assert_no_difference "@account.entries.count" do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_posted_window_test",
        amount: 75.00,
        currency: "USD",
        date: Date.today,
        name: "Online Order - Posted",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      assert_equal pending_entry.id, posted_entry.id
    end
  end

  test "does not reconcile pending from different source" do
    # Import pending from SimpleFIN
    pending_entry = @adapter.import_transaction(
      external_id: "simplefin_pending_source_test",
      amount: 30.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Pharmacy",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Import from different source (plaid) - should NOT match SimpleFIN pending
    assert_difference "@account.entries.count", 1 do
      plaid_entry = @adapter.import_transaction(
        external_id: "plaid_posted_source_test",
        amount: 30.00,
        currency: "USD",
        date: Date.today,
        name: "Pharmacy",
        source: "plaid",
        extra: { "plaid" => { "pending" => false } }
      )

      assert_not_equal pending_entry.id, plaid_entry.id
    end
  end

  test "does not reconcile when incoming transaction is also pending" do
    # Import first pending transaction
    pending_entry1 = @adapter.import_transaction(
      external_id: "simplefin_pending_1",
      amount: 45.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Store",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Import another pending transaction with different ID - should NOT match
    assert_difference "@account.entries.count", 1 do
      pending_entry2 = @adapter.import_transaction(
        external_id: "simplefin_pending_2",
        amount: 45.00,
        currency: "USD",
        date: Date.today,
        name: "Store",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => true } }
      )

      assert_not_equal pending_entry1.id, pending_entry2.id
    end
  end

  test "does not auto-claim pending when multiple same-amount candidates exist" do
    # Two distinct pendings with the same amount: amount/date alone cannot tell
    # which one the posted transaction belongs to (#2013).
    older_pending = @adapter.import_transaction(
      external_id: "simplefin_older_pending",
      amount: 60.00,
      currency: "USD",
      date: Date.today - 5.days,
      name: "Recurring Payment - Old",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    newer_pending = @adapter.import_transaction(
      external_id: "simplefin_newer_pending",
      amount: 60.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Recurring Payment - New",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    assert_difference "@account.entries.count", 1 do
      posted_entry = @adapter.import_transaction(
        external_id: "simplefin_posted_recurring",
        amount: 60.00,
        currency: "USD",
        date: Date.today,
        name: "Recurring Payment - Posted",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => false } }
      )

      assert_not_includes [ older_pending.id, newer_pending.id ], posted_entry.id
    end

    assert_equal "simplefin_older_pending", older_pending.reload.external_id
    assert_equal "simplefin_newer_pending", newer_pending.reload.external_id
    assert newer_pending.transaction.pending?
  end

  test "keeps a distinct same-amount pending when another one is ambiguous (#2013)" do
    # Two $20 ATM withdrawals pending, only one posts: neither pending may be
    # overwritten, otherwise the other withdrawal's external_id is lost for good.
    first = @adapter.import_transaction(
      external_id: "enable_banking_atm_1",
      amount: 20.00,
      currency: "USD",
      date: Date.today - 2.days,
      name: "ATM Withdrawal",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )
    second = @adapter.import_transaction(
      external_id: "enable_banking_atm_2",
      amount: 20.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "ATM Withdrawal",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )

    posted_entry = @adapter.import_transaction(
      external_id: "enable_banking_atm_booked",
      amount: 20.00,
      currency: "USD",
      date: Date.today,
      name: "ATM Withdrawal",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => false } }
    )

    assert posted_entry.transaction.extra["auto_claimed_pending_ids"].blank?
    assert_equal "enable_banking_atm_1", first.reload.external_id
    assert_equal "enable_banking_atm_2", second.reload.external_id
  end

  test "does not claim an excluded pending" do
    excluded_pending = @adapter.import_transaction(
      external_id: "simplefin_excluded_pending",
      amount: 35.00,
      currency: "USD",
      date: Date.today - 3.days,
      name: "Old Hold",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )
    excluded_pending.update!(excluded: true)

    live_pending = @adapter.import_transaction(
      external_id: "simplefin_live_pending",
      amount: 35.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Live Hold",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    posted_entry = @adapter.import_transaction(
      external_id: "simplefin_posted_hold",
      amount: 35.00,
      currency: "USD",
      date: Date.today,
      name: "Hold Posted",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => false } }
    )

    assert_equal live_pending.id, posted_entry.id
    assert_equal "simplefin_excluded_pending", excluded_pending.reload.external_id
  end

  # Every provider in Transaction::PENDING_PROVIDERS must be reconcilable, not just the
  # ones the lookup happened to spell out.
  test "find_pending_transaction covers every pending-capable provider" do
    Transaction::PENDING_PROVIDERS.each_with_index do |provider, index|
      amount = 10.00 + index
      pending = @adapter.import_transaction(
        external_id: "#{provider}_pending_#{index}",
        amount: amount,
        currency: "USD",
        date: Date.today - 1.day,
        name: "Pending #{provider}",
        source: provider,
        extra: { provider => { "pending" => true } }
      )

      result = @adapter.find_pending_transaction(
        date: Date.today,
        amount: amount,
        currency: "USD",
        source: provider
      )

      assert_equal pending.id, result&.id, "#{provider} pending transactions must be findable"
    end
  end

  test "find_pending_transaction returns nil when no pending transactions exist" do
    # Create a non-pending transaction
    @adapter.import_transaction(
      external_id: "simplefin_not_pending",
      amount: 40.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Regular Transaction",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => false } }
    )

    result = @adapter.find_pending_transaction(
      date: Date.today,
      amount: 40.00,
      currency: "USD",
      source: "simplefin"
    )

    assert_nil result
  end

  test "all pending reconciliation finders use transaction semantics for malformed flags" do
    exact = @adapter.import_transaction(
      external_id: "simplefin_unparseable_exact",
      amount: 49_231.17,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Exact Pending",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => "maybe" } }
    )
    fuzzy = @adapter.import_transaction(
      external_id: "simplefin_unparseable_fuzzy",
      amount: 77.00,
      currency: "USD",
      date: Date.today - 2.days,
      name: "Fuzzy Pending",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => "maybe" } }
    )
    merchant = ProviderMerchant.create!(
      provider_merchant_id: "pending-low-confidence",
      name: "Low Confidence Merchant",
      source: "simplefin"
    )
    low_confidence = @adapter.import_transaction(
      external_id: "simplefin_unparseable_low_confidence",
      amount: 50.00,
      currency: "USD",
      date: Date.today - 3.days,
      name: "Low Confidence Pending",
      source: "simplefin",
      merchant: merchant,
      extra: { "simplefin" => { "pending" => "maybe" } }
    )

    [ exact, fuzzy, low_confidence ].each { |entry| assert entry.transaction.pending? }
    assert_equal exact.id, @adapter.find_pending_transaction(
      date: Date.today, amount: 49_231.17, currency: "USD", source: "simplefin"
    ).id
    assert_equal fuzzy.id, @adapter.find_pending_transaction_fuzzy(
      date: Date.today, amount: 100, currency: "USD", source: "simplefin", name: "Fuzzy Pending"
    ).id
    assert_equal low_confidence.id, @adapter.find_pending_transaction_low_confidence(
      date: Date.today, amount: 100, currency: "USD", source: "simplefin",
      merchant_id: merchant.id, name: "Low Confidence Pending"
    ).id
  end

  test "all pending reconciliation finders exclude explicit false flags" do
    exact = @adapter.import_transaction(
      external_id: "simplefin_false_exact",
      amount: 49_232.17,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Exact Posted",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => "false" } }
    )
    fuzzy = @adapter.import_transaction(
      external_id: "simplefin_false_fuzzy",
      amount: 77.00,
      currency: "USD",
      date: Date.today - 2.days,
      name: "Fuzzy Posted",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => "false" } }
    )
    merchant = ProviderMerchant.create!(
      provider_merchant_id: "pending-false-low-confidence",
      name: "False Low Confidence Merchant",
      source: "simplefin"
    )
    low_confidence = @adapter.import_transaction(
      external_id: "simplefin_false_low_confidence",
      amount: 50.00,
      currency: "USD",
      date: Date.today - 3.days,
      name: "Low Confidence Posted",
      source: "simplefin",
      merchant: merchant,
      extra: { "simplefin" => { "pending" => "false" } }
    )

    [ exact, fuzzy, low_confidence ].each { |entry| assert_not entry.transaction.pending? }
    assert_nil @adapter.find_pending_transaction(
      date: Date.today, amount: 49_232.17, currency: "USD", source: "simplefin"
    )
    assert_nil @adapter.find_pending_transaction_fuzzy(
      date: Date.today, amount: 100, currency: "USD", source: "simplefin", name: "Fuzzy Posted"
    )
    assert_nil @adapter.find_pending_transaction_low_confidence(
      date: Date.today, amount: 100, currency: "USD", source: "simplefin",
      merchant_id: merchant.id, name: "Low Confidence Posted"
    )
  end

  # ============================================================================
  # Critical Direction Fix Tests (CITGO Bug Prevention)
  # ============================================================================

  test "does not match pending transaction that is AFTER the posted date (direction fix)" do
    # This is the CITGO bug scenario:
    # - Posted transaction on Dec 31
    # - Pending transaction on Jan 8 (AFTER the posted)
    # - These should NOT match because pending MUST come BEFORE posted

    # First, import a POSTED transaction on an earlier date
    posted_entry = @adapter.import_transaction(
      external_id: "simplefin_posted_dec31",
      amount: 6.67,
      currency: "USD",
      date: Date.today - 8.days, # Dec 31 (earlier)
      name: "CITGO Gas Station",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => false } }
    )

    # Now import a PENDING transaction on a LATER date
    # This should NOT be matched because the date direction is wrong
    assert_difference "@account.entries.count", 1 do
      pending_entry = @adapter.import_transaction(
        external_id: "simplefin_pending_jan8",
        amount: 6.65, # Similar but different amount
        currency: "USD",
        date: Date.today, # Jan 8 (later)
        name: "CITGO Gas Station",
        source: "simplefin",
        extra: { "simplefin" => { "pending" => true } }
      )

      # Should be a DIFFERENT entry - not matched to the earlier posted one
      assert_not_equal posted_entry.id, pending_entry.id
      assert pending_entry.transaction.pending?
    end
  end

  test "find_pending_transaction only searches backward in time" do
    # Create a pending transaction in the FUTURE (after the posted date we'll search from)
    # This should NOT be found because pending must be ON or BEFORE posted
    future_pending = @adapter.import_transaction(
      external_id: "simplefin_future_pending",
      amount: 50.00,
      currency: "USD",
      date: Date.today + 3.days, # Future date
      name: "Future Transaction",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Search from today - should NOT find the future pending
    result = @adapter.find_pending_transaction(
      date: Date.today,
      amount: 50.00,
      currency: "USD",
      source: "simplefin"
    )

    assert_nil result, "Should not find pending transactions that are in the future relative to the posted date"
  end

  test "find_pending_transaction finds pending transaction that is before posted date" do
    # Create a pending transaction in the PAST (before the posted date)
    # This SHOULD be found
    past_pending = @adapter.import_transaction(
      external_id: "simplefin_past_pending",
      amount: 75.00,
      currency: "USD",
      date: Date.today - 3.days, # 3 days ago
      name: "Past Transaction",
      source: "simplefin",
      extra: { "simplefin" => { "pending" => true } }
    )

    # Search from today - should find the past pending
    result = @adapter.find_pending_transaction(
      date: Date.today,
      amount: 75.00,
      currency: "USD",
      source: "simplefin"
    )

    assert_equal past_pending.id, result.id
  end

  # ============================================================================
  # Plaid pending_transaction_id Tests
  # ============================================================================

  test "reconciles pending via Plaid pending_transaction_id" do
    # Import a pending transaction
    pending_entry = @adapter.import_transaction(
      external_id: "plaid_pending_abc",
      amount: 42.00,
      currency: "USD",
      date: Date.today - 2.days,
      name: "Coffee Shop",
      source: "plaid",
      extra: { "plaid" => { "pending" => true } }
    )

    # Import posted with pending_transaction_id linking to the pending
    assert_no_difference "@account.entries.count" do
      posted_entry = @adapter.import_transaction(
        external_id: "plaid_posted_xyz",
        amount: 42.00,
        currency: "USD",
        date: Date.today,
        name: "Coffee Shop",
        source: "plaid",
        pending_transaction_id: "plaid_pending_abc", # Links to pending
        extra: { "plaid" => { "pending" => false, "pending_transaction_id" => "plaid_pending_abc" } }
      )

      # Should claim the pending entry
      assert_equal pending_entry.id, posted_entry.id
      assert_equal "plaid_posted_xyz", posted_entry.external_id
      assert_not posted_entry.transaction.pending?
    end
  end

  test "a booking linked to its pending by id claims that pending, not a receipt of the same amount" do
    pending = @adapter.import_transaction(
      external_id: "plaid_pending_receipt", amount: 42.00, currency: "USD", date: Date.today - 2.days,
      name: "Coffee Shop", source: "plaid", extra: { "plaid" => { "pending" => true } }
    )
    receipt = create_receipt_entry(date: Date.today - 1.day, amount: 42.00)

    posted = @adapter.import_transaction(
      external_id: "plaid_posted_receipt", amount: 42.00, currency: "USD", date: Date.today,
      name: "Coffee Shop", source: "plaid", pending_transaction_id: "plaid_pending_receipt",
      extra: { "plaid" => { "pending" => false } }
    )

    assert_equal pending.id, posted.id
    assert_nil receipt.reload.external_id
  end

  test "a booking linked to its pending by id claims that pending, not a receipt from the same day" do
    pending = @adapter.import_transaction(
      external_id: "plaid_pending_same_day", amount: 42.00, currency: "USD", date: Date.today - 2.days,
      name: "Coffee Shop", source: "plaid", extra: { "plaid" => { "pending" => true } }
    )
    receipt = create_receipt_entry(date: Date.today, amount: 42.00)

    posted = @adapter.import_transaction(
      external_id: "plaid_posted_same_day", amount: 42.00, currency: "USD", date: Date.today,
      name: "Coffee Shop", source: "plaid", pending_transaction_id: "plaid_pending_same_day",
      extra: { "plaid" => { "pending" => false } }
    )

    assert_equal pending.id, posted.id
    assert_nil receipt.reload.external_id
  end

  test "preserves transaction tags when re-importing existing transaction" do
    tag = Tag.create!(name: "Salary", family: @family)

    # Create initial transaction
    entry = @adapter.import_transaction(
      external_id: "plaid_tag_test",
      amount: 1000.00,
      currency: "USD",
      date: Date.today,
      name: "Paycheck",
      source: "plaid"
    )

    # Add tag to the transaction (simulating user or rule action)
    entry.transaction.tags << tag
    entry.transaction.save!
    assert_equal [ tag ], entry.transaction.reload.tags

    # Re-import the same transaction with updated data
    assert_no_difference "@account.entries.count" do
      updated_entry = @adapter.import_transaction(
        external_id: "plaid_tag_test",
        amount: 1000.00,
        currency: "USD",
        date: Date.today,
        name: "Updated Paycheck Name",
        source: "plaid"
      )

      assert_equal entry.id, updated_entry.id
      # Tags should be preserved
      assert_equal [ tag ], updated_entry.transaction.reload.tags
    end
  end

  test "Plaid pending_transaction_id takes priority over amount matching" do
    # Create TWO pending transactions with same amount
    pending1 = @adapter.import_transaction(
      external_id: "plaid_pending_1",
      amount: 25.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Store A",
      source: "plaid",
      extra: { "plaid" => { "pending" => true } }
    )

    pending2 = @adapter.import_transaction(
      external_id: "plaid_pending_2",
      amount: 25.00,
      currency: "USD",
      date: Date.today - 1.day,
      name: "Store B",
      source: "plaid",
      extra: { "plaid" => { "pending" => true } }
    )

    # Import posted that explicitly links to pending2 via pending_transaction_id
    assert_no_difference "@account.entries.count" do
      posted_entry = @adapter.import_transaction(
        external_id: "plaid_posted_linked",
        amount: 25.00,
        currency: "USD",
        date: Date.today,
        name: "Store B",
        source: "plaid",
        pending_transaction_id: "plaid_pending_2", # Explicitly links to pending2
        extra: { "plaid" => { "pending" => false } }
      )

      # Should claim pending2 specifically (not pending1)
      assert_equal pending2.id, posted_entry.id
      assert_equal "plaid_posted_linked", posted_entry.external_id
    end

    # pending1 should still exist as pending
    pending1.reload
    assert_equal "plaid_pending_1", pending1.external_id
  end

  # =========================================================================
  # Same-external-id pending → booked (e.g. Revolut Italy via Enable Banking)
  # Some ASPSPs reuse the same transaction_id for pending and booked, so the
  # entry is found by find_or_initialize_by (persisted), bypassing auto-claim.
  # =========================================================================

  test "clears pending flag when same external_id is reused for booked version (not user-modified)" do
    pending_entry = @adapter.import_transaction(
      external_id: "eb_same_id_123",
      amount: 30.0,
      currency: "EUR",
      date: Date.today - 2.days,
      name: "Piero Fiorista",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )
    assert pending_entry.transaction.pending?, "entry should start as pending"

    # Booked version arrives with the SAME external_id (Revolut Italy behaviour).
    # extra is nil (no FX, no MCC) so the deep-merge block would normally be skipped.
    assert_no_difference "@account.entries.count" do
      booked_entry = @adapter.import_transaction(
        external_id: "eb_same_id_123",
        amount: 30.0,
        currency: "EUR",
        date: Date.today,
        name: "Piero Fiorista",
        source: "enable_banking",
        extra: nil
      )

      assert_equal pending_entry.id, booked_entry.id, "should update the same entry"
      assert_not booked_entry.transaction.pending?,
        "pending flag should be cleared even when extra is nil"
    end
  end

  test "clears pending flag when same external_id reused and entry is user-modified (Revolut Italy)" do
    pending_entry = @adapter.import_transaction(
      external_id: "eb_same_id_user_mod",
      amount: 50.0,
      currency: "EUR",
      date: Date.today - 3.days,
      name: "Clean Center",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )
    assert pending_entry.transaction.pending?, "entry should start as pending"

    # User categorises the pending entry — sets user_modified = true
    pending_entry.mark_user_modified!
    assert pending_entry.reload.user_modified?, "entry should be marked user-modified"

    # Booked version with the same external_id arrives — protection check would normally
    # return early and leave the pending badge intact.
    assert_no_difference "@account.entries.count" do
      booked_entry = @adapter.import_transaction(
        external_id: "eb_same_id_user_mod",
        amount: 50.0,
        currency: "EUR",
        date: Date.today,
        name: "Clean Center",
        source: "enable_banking",
        extra: nil
      )

      assert_equal pending_entry.id, booked_entry.id, "should reference the same entry"
      booked_entry.reload
      assert_not booked_entry.transaction.pending?,
        "pending flag must be cleared even for user-modified entries"
    end
  end

  # Provider metadata is not user-editable, so a user edit elsewhere on the entry
  # must not freeze it: the drawer has to reflect what the provider last sent,
  # including dropping fields it no longer sends.
  test "refreshes provider metadata on a user-modified entry" do
    entry = @adapter.import_transaction(
      external_id: "user_mod_extra",
      amount: 12.0,
      currency: "USD",
      date: Date.today,
      name: "Amazon",
      source: "plaid",
      extra: { "plaid" => { "payment_channel" => "online", "payment_meta" => { "payee" => "Amazon" } } },
      replace_extra_namespaces: [ "plaid" ]
    )

    entry.transaction.lock_attr!(:category_id)
    entry.mark_user_modified!

    @adapter.import_transaction(
      external_id: "user_mod_extra",
      amount: 12.0,
      currency: "USD",
      date: Date.today,
      name: "Amazon",
      source: "plaid",
      extra: { "plaid" => { "payment_channel" => "in store" } },
      replace_extra_namespaces: [ "plaid" ]
    )

    plaid_extra = entry.reload.transaction.extra.fetch("plaid")
    assert_equal "in store", plaid_extra["payment_channel"]
    assert_nil plaid_extra["payment_meta"], "a dropped field must not survive on a user-modified entry"
  end

  # determine_skip_reason reports "user_modified" before it checks import_locked?,
  # so an entry with both flags reaches that branch. Import ownership wins.
  test "leaves metadata alone on an entry that is also import-locked" do
    entry = @adapter.import_transaction(
      external_id: "user_mod_import_locked",
      amount: 12.0,
      currency: "USD",
      date: Date.today,
      name: "Amazon",
      source: "plaid",
      extra: { "plaid" => { "payment_channel" => "online" } },
      replace_extra_namespaces: [ "plaid" ]
    )

    entry.update!(import_locked: true)
    entry.mark_user_modified!

    @adapter.import_transaction(
      external_id: "user_mod_import_locked",
      amount: 12.0,
      currency: "USD",
      date: Date.today,
      name: "Amazon",
      source: "plaid",
      extra: { "plaid" => { "payment_channel" => "in store" } },
      replace_extra_namespaces: [ "plaid" ]
    )

    assert_equal "online", entry.reload.transaction.extra.dig("plaid", "payment_channel")
  end

  # extra is not uniformly provider-owned. Transaction#exchange_rate lives at
  # extra["exchange_rate"], is editable through the transaction form, and drives
  # balance conversion — so refreshing a protected entry must touch only the
  # namespaces the provider declared, not the whole payload.
  test "refreshing a protected entry leaves user-owned extra keys alone" do
    entry = @adapter.import_transaction(
      external_id: "user_mod_exchange_rate",
      amount: 12.0,
      currency: "EUR",
      date: Date.today,
      name: "Wise transfer",
      source: "wise",
      extra: { "exchange_rate" => "1.05", "wise" => { "status" => "pending" } },
      replace_extra_namespaces: [ "wise" ]
    )

    # The user corrects the rate by hand, which protects the entry.
    entry.transaction.update!(exchange_rate: "1.23")
    entry.mark_user_modified!

    @adapter.import_transaction(
      external_id: "user_mod_exchange_rate",
      amount: 12.0,
      currency: "EUR",
      date: Date.today,
      name: "Wise transfer",
      source: "wise",
      extra: { "exchange_rate" => "1.05", "wise" => { "status" => "outgoing_payment_sent" } },
      replace_extra_namespaces: [ "wise" ]
    )

    refreshed = entry.reload.transaction

    assert_equal "1.23", refreshed.extra["exchange_rate"].to_s,
      "the provider must not overwrite a rate the user typed"
    assert_equal "outgoing_payment_sent", refreshed.extra.dig("wise", "status"),
      "the provider's own namespace should still refresh"
  end

  # A provider key holding anything but an object says nothing about that
  # provider, and Transaction.pending_extra? skips it the way pending_sql does.
  # Hash#dig raised TypeError on such a value instead, and these reads sit
  # inside Account.transaction with no rescue between them and the caller, so a
  # single malformed namespace aborted the whole import. simplefin is first in
  # PENDING_PROVIDERS, so the malformed key is always reached.
  test "a scalar provider value in an incoming payload does not abort the import" do
    entry = nil

    assert_difference "@account.entries.count", 1 do
      entry = @adapter.import_transaction(
        external_id: "scalar_incoming_flag",
        amount: 12.0,
        currency: "EUR",
        date: Date.today,
        name: "Scalar Provider",
        source: "enable_banking",
        extra: { "simplefin" => "oops", "akahu" => { "pending" => true } }
      )
    end

    assert entry.transaction.pending?,
      "the well-formed provider flag still decides when another namespace is malformed"
  end

  test "a scalar provider value in a stored flag does not abort clearing it" do
    pending_entry = @adapter.import_transaction(
      external_id: "eb_scalar_stored",
      amount: 30.0,
      currency: "EUR",
      date: Date.today - 2.days,
      name: "Scalar Stored",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )
    pending_entry.transaction.update!(extra: { "simplefin" => "oops", "enable_banking" => { "pending" => true } })
    assert pending_entry.transaction.reload.pending?, "entry should start as pending"

    assert_no_difference "@account.entries.count" do
      booked_entry = @adapter.import_transaction(
        external_id: "eb_scalar_stored",
        amount: 30.0,
        currency: "EUR",
        date: Date.today,
        name: "Scalar Stored",
        source: "enable_banking",
        extra: nil
      )

      assert_not booked_entry.transaction.reload.pending?,
        "the stale flag is cleared past the malformed namespace"
    end
  end

  test "a scalar provider value in a stored flag does not abort the user-modified path" do
    pending_entry = @adapter.import_transaction(
      external_id: "eb_scalar_user_mod",
      amount: 50.0,
      currency: "EUR",
      date: Date.today - 3.days,
      name: "Scalar User Modified",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )
    pending_entry.transaction.update!(extra: { "simplefin" => "oops", "enable_banking" => { "pending" => true } })
    pending_entry.mark_user_modified!

    assert_no_difference "@account.entries.count" do
      booked_entry = @adapter.import_transaction(
        external_id: "eb_scalar_user_mod",
        amount: 50.0,
        currency: "EUR",
        date: Date.today,
        name: "Scalar User Modified",
        source: "enable_banking",
        extra: nil
      )

      assert_not booked_entry.transaction.reload.pending?,
        "the stale flag is cleared for a user-modified entry past the malformed namespace"
    end
  end

  # The stored flag is cast the way #pending? casts it. Read for truthiness
  # instead, the string "false" counted as pending and the booked sync deleted
  # a flag that was never set.
  test "a stored pending flag of \"false\" is left alone when the booked version arrives" do
    pending_entry = @adapter.import_transaction(
      external_id: "eb_false_flag",
      amount: 18.0,
      currency: "EUR",
      date: Date.today - 1.day,
      name: "False Flag",
      source: "enable_banking",
      extra: { "enable_banking" => { "pending" => true } }
    )
    pending_entry.transaction.update!(extra: { "enable_banking" => { "pending" => "false" } })
    assert_not pending_entry.transaction.reload.pending?, "\"false\" does not mark a transaction pending"

    @adapter.import_transaction(
      external_id: "eb_false_flag",
      amount: 18.0,
      currency: "EUR",
      date: Date.today,
      name: "False Flag",
      source: "enable_banking",
      extra: nil
    )

    assert_equal "false", pending_entry.transaction.reload.extra.dig("enable_banking", "pending"),
      "a flag that does not mark the transaction pending is not cleared"
  end

  private

    def capture_sql_queries
      queries = []
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        next if payload[:cached]
        next if %w[SCHEMA TRANSACTION].include?(payload[:name])

        queries << payload[:sql].squish
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        yield
      end

      queries
    end

    def provider_holding_setup
      account = accounts(:investment)
      account_provider = AccountProvider.create!(account: account, provider: plaid_accounts(:one))
      [ account, Account::ProviderImportAdapter.new(account), account_provider ]
    end

    # One provider snapshot per day, identified the way the daily-snapshot
    # processors do it: the provider's id suffixed with the date.
    def import_daily_holding(adapter, account_provider, security, date, cost_basis: nil)
      adapter.import_holding(
        security: security,
        quantity: 10,
        amount: 1000,
        currency: "USD",
        date: date,
        price: 100,
        cost_basis: cost_basis,
        external_id: "provider_lot_#{date}",
        source: "plaid",
        account_provider_id: account_provider.id
      )
    end

    # A provider that sends no external_id (Plaid, Indexa Capital, SnapTrade
    # securities): the row is keyed by security, date and currency.
    def import_holding_without_external_id(adapter, account_provider, security, date, quantity: 10, cost_basis: nil)
      adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: quantity * 100,
        currency: "USD",
        date: date,
        price: 100,
        cost_basis: cost_basis,
        source: "plaid",
        account_provider_id: account_provider.id
      )
    end

    # Locked and user-modified, the way TransactionsController#create leaves a
    # transaction the user typed in.
    def create_receipt_entry(date:, amount:)
      entry = @account.entries.create!(
        date: date, amount: amount, currency: "USD", name: "Corner Grocer",
        entryable: Transaction.new
      )
      attach_receipt(entry)
      entry.lock_saved_attributes!
      entry
    end

    def create_user_entered_transaction(date:, amount:, name:)
      entry = @account.entries.create!(date: date, amount: amount, currency: "USD", name: name, entryable: Transaction.new)
      entry.lock_saved_attributes!
      entry.mark_user_modified!
      entry
    end
end
