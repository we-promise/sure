require "test_helper"

class PlaidItem::AccountsSnapshotTest < ActiveSupport::TestCase
  setup do
    @plaid_item = plaid_items(:one)
    @plaid_item.plaid_accounts.destroy_all # Clean slate

    @plaid_provider = mock
    @snapshot = PlaidItem::AccountsSnapshot.new(@plaid_item, plaid_provider: @plaid_provider)
  end

  test "fetches accounts" do
    @plaid_provider.expects(:get_item_accounts).with(@plaid_item.access_token).returns(
      OpenStruct.new(accounts: [])
    )
    @snapshot.accounts
  end

  test "leaves out accounts that report no balance" do
    card = OpenStruct.new(
      account_id: "card",
      type: "credit",
      subtype: "credit card",
      balances: OpenStruct.new(current: 120.5, available: nil)
    )
    bill_pay = OpenStruct.new(
      account_id: "bill_pay",
      type: "depository",
      subtype: "checking",
      balances: OpenStruct.new(current: nil, available: nil)
    )
    @plaid_provider.expects(:get_item_accounts).with(@plaid_item.access_token).returns(
      OpenStruct.new(accounts: [ card, bill_pay ])
    ).once

    assert_difference -> { DebugLogEntry.where(source: "PlaidItem::AccountsSnapshot").count }, 1 do
      assert_equal [ "card" ], @snapshot.accounts.map(&:account_id)
      assert_equal [ "card" ], @snapshot.accounts.map(&:account_id)
    end
  end

  test "keeps an already imported account that reports no balance" do
    @plaid_item.plaid_accounts.create!(
      plaid_id: "card",
      name: "Card",
      plaid_type: "credit",
      currency: "USD",
      current_balance: 120.5
    )
    card = OpenStruct.new(
      account_id: "card",
      type: "credit",
      subtype: "credit card",
      balances: OpenStruct.new(current: nil, available: nil)
    )
    @plaid_provider.expects(:get_item_accounts).with(@plaid_item.access_token).returns(
      OpenStruct.new(accounts: [ card ])
    ).once

    assert_no_difference -> { DebugLogEntry.count } do
      assert_equal [ "card" ], @snapshot.accounts.map(&:account_id)
    end
  end

  test "fetches transactions data if item supports transactions and any accounts present" do
    @plaid_item.update!(available_products: [ "transactions" ], billed_products: [])

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(
        account_id: "123",
        type: "depository"
      )
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: nil).returns(
      OpenStruct.new(
        added: [],
        modified: [],
        removed: [],
        cursor: "test_cursor_1"
      )
    ).once
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).never

    @snapshot.get_account_data("123")
  end

  test "does not fetch transactions if no accounts" do
    @plaid_item.update!(available_products: [ "transactions" ], billed_products: [])

    @snapshot.expects(:accounts).returns([]).at_least_once

    @plaid_provider.expects(:get_transactions).never
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).never

    @snapshot.get_account_data("123")
  end

  test "updates next_cursor when fetching transactions" do
    @plaid_item.update!(available_products: [ "transactions" ], billed_products: [], next_cursor: "test_cursor_1")

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(
        account_id: "123",
        type: "depository"
      )
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: "test_cursor_1").returns(
      OpenStruct.new(
        added: [],
        modified: [],
        removed: [],
        cursor: "test_cursor_2"
      )
    ).once

    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).never

    @snapshot.get_account_data("123")
  end

  test "fetches investments data if item supports investments and investment accounts present" do
    @plaid_item.update!(available_products: [ "investments" ], billed_products: [])

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(
        account_id: "123",
        type: "investment"
      )
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).never
    @plaid_provider.expects(:get_item_investments).with(@plaid_item.access_token).once
    @plaid_provider.expects(:get_item_liabilities).never

    @snapshot.get_account_data("123")
  end

  test "keeps securities for an investment account with holdings but no investment transactions" do
    @plaid_item.update!(available_products: [ "investments" ], billed_products: [])
    @snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: "123", type: "investment") ])

    security = OpenStruct.new(security_id: "sec_1", ticker_symbol: "VTI")
    @plaid_provider.expects(:get_item_investments).with(@plaid_item.access_token).returns(
      OpenStruct.new(
        holdings: [ OpenStruct.new(account_id: "123", security_id: "sec_1") ],
        transactions: [],
        securities: [ security ]
      )
    )

    investments = @snapshot.get_account_data("123").investments_data

    assert_equal [ "sec_1" ], investments.holdings.map(&:security_id)
    assert_equal [ security ], investments.securities
  end

  test "has no securities for an investment account with neither holdings nor transactions" do
    @plaid_item.update!(available_products: [ "investments" ], billed_products: [])
    @snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: "123", type: "investment") ])

    @plaid_provider.expects(:get_item_investments).with(@plaid_item.access_token).returns(
      OpenStruct.new(
        holdings: [ OpenStruct.new(account_id: "other", security_id: "sec_1") ],
        transactions: [],
        securities: [ OpenStruct.new(security_id: "sec_1") ]
      )
    )

    assert_empty @snapshot.get_account_data("123").investments_data.securities
  end

  test "does not fetch investments if no investment accounts" do
    @plaid_item.update!(available_products: [ "investments" ], billed_products: [])

    @snapshot.expects(:accounts).returns([]).at_least_once

    @plaid_provider.expects(:get_transactions).never
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).never

    @snapshot.get_account_data("123")
  end

  test "skips investments the institution does not support without failing the sync" do
    # A Depository link asks for investments as an additionally consented
    # product, and Link records the consent even when the bank lacks it.
    @plaid_item.update!(
      available_products: [ "auth", "balance", "identity", "transactions_refresh" ],
      billed_products: [ "transactions" ],
      raw_payload: { "consented_products" => [ "transactions", "investments" ] }
    )

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(account_id: "123", type: "depository", subtype: "checking"),
      OpenStruct.new(account_id: "456", type: "investment", subtype: "brokerage")
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: nil).returns(
      OpenStruct.new(
        added: [ OpenStruct.new(account_id: "123") ],
        modified: [],
        removed: [],
        cursor: "test_cursor_1"
      )
    ).once
    @plaid_provider.expects(:get_item_investments).with(@plaid_item.access_token).raises(
      Plaid::ApiError.new(code: 400, response_body: { "error_code" => "PRODUCTS_NOT_SUPPORTED" }.to_json)
    ).once
    @plaid_provider.expects(:get_item_liabilities).never

    assert_difference -> { DebugLogEntry.where(source: "PlaidItem::AccountsSnapshot").count }, 1 do
      checking = @snapshot.get_account_data("123")
      assert_equal 1, checking.transactions_data.added.size
      assert_nil checking.investments_data
      assert_nil @snapshot.get_account_data("456").investments_data
    end
  end

  test "skips optional investments the user did not grant" do
    @plaid_item.update!(
      available_products: [ "investments" ],
      billed_products: [ "transactions" ],
      raw_payload: { "consented_products" => [ "transactions", "investments" ] }
    )

    %w[ACCESS_NOT_GRANTED NO_INVESTMENT_ACCOUNTS].each do |error_code|
      provider = mock
      snapshot = PlaidItem::AccountsSnapshot.new(@plaid_item, plaid_provider: provider)
      snapshot.expects(:accounts).returns([
        OpenStruct.new(account_id: "123", type: "investment", subtype: "brokerage")
      ]).at_least_once
      provider.expects(:get_transactions).returns(
        OpenStruct.new(added: [], modified: [], removed: [], cursor: "test_cursor_1")
      )
      provider.expects(:get_item_investments).raises(
        Plaid::ApiError.new(code: 400, response_body: { "error_code" => error_code }.to_json)
      ).once

      assert_difference -> { DebugLogEntry.where(source: "PlaidItem::AccountsSnapshot").count }, 1 do
        assert_nil snapshot.get_account_data("123").investments_data
      end
    end
  end

  test "still raises unavailable-investments errors once investments was added to the item" do
    @plaid_item.update!(available_products: [], billed_products: [ "investments" ])

    %w[PRODUCTS_NOT_SUPPORTED ACCESS_NOT_GRANTED NO_INVESTMENT_ACCOUNTS].each do |error_code|
      provider = mock
      snapshot = PlaidItem::AccountsSnapshot.new(@plaid_item, plaid_provider: provider)
      snapshot.expects(:accounts).returns([
        OpenStruct.new(account_id: "123", type: "investment", subtype: "brokerage")
      ]).at_least_once
      provider.expects(:get_item_investments).raises(
        Plaid::ApiError.new(code: 400, response_body: { "error_code" => error_code }.to_json)
      )

      assert_raises(Plaid::ApiError) { snapshot.get_account_data("123") }
    end
  end

  test "fetches investments for a cash management account once investments was added to the item" do
    @plaid_item.update!(available_products: [], billed_products: [ "investments" ])
    @snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: "123", type: "depository", subtype: "cash management") ])
    @plaid_provider.expects(:get_item_investments).with(@plaid_item.access_token).returns(
      OpenStruct.new(holdings: [ OpenStruct.new(account_id: "123", security_id: "sec_1") ], transactions: [], securities: [])
    ).once

    assert_equal [ "sec_1" ], @snapshot.get_account_data("123").investments_data.holdings.map(&:security_id)
  end

  test "does not add investments to an item for a cash management account" do
    # Consented but not billed: the first call would start billing for it.
    @plaid_item.update!(
      available_products: [ "investments" ],
      billed_products: [],
      raw_payload: { "consented_products" => [ "investments" ] }
    )
    @snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: "123", type: "depository", subtype: "cash management") ])
    @plaid_provider.expects(:get_item_investments).never

    assert_nil @snapshot.get_account_data("123").investments_data
  end

  test "does not fetch investments for other depository accounts" do
    @plaid_item.update!(available_products: [], billed_products: [ "investments" ])
    @snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: "123", type: "depository", subtype: "checking") ])
    @plaid_provider.expects(:get_item_investments).never

    assert_nil @snapshot.get_account_data("123").investments_data
  end

  test "a cash management account without investments does not fail the sync" do
    @plaid_item.update!(available_products: [], billed_products: [ "investments" ])
    @snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: "123", type: "depository", subtype: "cash management") ])
    @plaid_provider.expects(:get_item_investments).raises(
      Plaid::ApiError.new(code: 400, response_body: { "error_code" => "NO_INVESTMENT_ACCOUNTS" }.to_json)
    ).once

    assert_nil @snapshot.get_account_data("123").investments_data
  end

  test "still raises unavailable-investments errors for a cash management account with stored holdings" do
    @plaid_item.update!(available_products: [], billed_products: [ "investments" ])
    @plaid_item.plaid_accounts.create!(
      plaid_id: "123", name: "CMA", plaid_type: "depository", plaid_subtype: "cash management", currency: "USD", current_balance: 1000,
      raw_holdings_payload: {
        holdings: [ { security_id: "sec_1", quantity: 1000, institution_price: 1 } ],
        securities: [ { security_id: "sec_1", ticker_symbol: "SPAXX", type: "mutual fund", is_cash_equivalent: true } ]
      }
    )
    @snapshot.stubs(:accounts).returns([ OpenStruct.new(account_id: "123", type: "depository", subtype: "cash management") ])
    @plaid_provider.expects(:get_item_investments).raises(
      Plaid::ApiError.new(code: 400, response_body: { "error_code" => "NO_INVESTMENT_ACCOUNTS" }.to_json)
    )

    assert_raises(Plaid::ApiError) { @snapshot.get_account_data("123") }
  end

  test "stored holdings of an account Plaid no longer returns don't fail the sync, unless it reissued the account's ID" do
    @plaid_item.update!(available_products: [], billed_products: [ "investments" ])
    @plaid_item.plaid_accounts.create!(
      plaid_id: "old", name: "Brokerage", plaid_type: "investment", plaid_subtype: "brokerage", currency: "USD", current_balance: 1000,
      raw_payload: { persistent_account_id: "persistent" },
      raw_holdings_payload: { holdings: [ { security_id: "sec_1", quantity: 10, institution_price: 100 } ], securities: [] }
    )
    @plaid_provider.stubs(:get_item_investments).raises(
      Plaid::ApiError.new(code: 400, response_body: { "error_code" => "NO_INVESTMENT_ACCOUNTS" }.to_json)
    )
    snapshot_for = lambda do |persistent_id|
      PlaidItem::AccountsSnapshot.new(@plaid_item, plaid_provider: @plaid_provider).tap do |snapshot|
        snapshot.stubs(:accounts).returns([
          OpenStruct.new(account_id: "123", persistent_account_id: persistent_id, type: "depository", subtype: "cash management")
        ])
      end
    end

    assert_nil snapshot_for.call("other").get_account_data("123").investments_data
    assert_raises(Plaid::ApiError) { snapshot_for.call("persistent").get_account_data("123") }
  end

  test "still raises other investments errors" do
    @plaid_item.update!(
      available_products: [],
      billed_products: [ "transactions" ],
      raw_payload: { "consented_products" => [ "transactions", "investments" ] }
    )

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(account_id: "123", type: "investment", subtype: "brokerage")
    ]).at_least_once
    @plaid_provider.stubs(:get_transactions).returns(
      OpenStruct.new(added: [], modified: [], removed: [], cursor: "test_cursor_1")
    )
    @plaid_provider.expects(:get_item_investments).raises(
      Plaid::ApiError.new(code: 400, response_body: { "error_code" => "ITEM_LOGIN_REQUIRED" }.to_json)
    )

    assert_raises(Plaid::ApiError) { @snapshot.get_account_data("123") }
  end

  test "fetches liabilities data if item supports liabilities and liabilities accounts present" do
    @plaid_item.update!(available_products: [], billed_products: [ "liabilities" ])

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(
        account_id: "123",
        type: "loan",
        subtype: "student"
      )
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).never
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).with(@plaid_item.access_token).once

    @snapshot.get_account_data("123")
  end

  test "does not fetch liabilities if no liabilities accounts" do
    @plaid_item.update!(available_products: [], billed_products: [ "liabilities" ])

    @snapshot.expects(:accounts).returns([]).at_least_once

    @plaid_provider.expects(:get_transactions).never
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).never

    @snapshot.get_account_data("123")
  end

  test "fetches liabilities for a credit account when liabilities was an additionally consented product" do
    @plaid_item.update!(
      available_products: [],
      billed_products: [],
      raw_payload: { "consented_products" => [ "liabilities" ] }
    )

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(
        account_id: "123",
        type: "credit",
        subtype: "credit card"
      )
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).never
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).with(@plaid_item.access_token).once

    @snapshot.get_account_data("123")
  end

  test "skips liabilities the institution does not support without failing the sync" do
    # A Credit Card link asks for liabilities as an optional product, and Link
    # records the consent even when the issuer lacks it (e.g. Bilt Rewards).
    @plaid_item.update!(
      available_products: [],
      billed_products: [ "transactions" ],
      raw_payload: { "consented_products" => [ "transactions", "liabilities" ] }
    )

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(account_id: "123", type: "credit", subtype: "credit card"),
      OpenStruct.new(account_id: "456", type: "credit", subtype: "credit card")
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: nil).returns(
      OpenStruct.new(
        added: [],
        modified: [],
        removed: [],
        cursor: "test_cursor_1"
      )
    ).once
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).with(@plaid_item.access_token).raises(
      Plaid::ApiError.new(code: 400, response_body: { "error_code" => "PRODUCTS_NOT_SUPPORTED" }.to_json)
    ).once

    assert_difference -> { DebugLogEntry.where(source: "PlaidItem::AccountsSnapshot").count }, 1 do
      assert_nil @snapshot.get_account_data("123").liabilities_data
      assert_nil @snapshot.get_account_data("456").liabilities_data
    end
  end

  test "still raises other liabilities errors" do
    @plaid_item.update!(available_products: [], billed_products: [ "liabilities" ])

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(account_id: "123", type: "credit", subtype: "credit card")
    ]).at_least_once

    @plaid_provider.expects(:get_item_liabilities).raises(
      Plaid::ApiError.new(code: 400, response_body: { "error_code" => "ITEM_LOGIN_REQUIRED" }.to_json)
    )

    assert_raises(Plaid::ApiError) { @snapshot.get_account_data("123") }
  end

  test "skips optional liabilities the user did not grant" do
    # With liabilities optional, Plaid still creates the Item when the user
    # withholds the OAuth permission, and /liabilities/get then fails.
    @plaid_item.update!(
      available_products: [],
      billed_products: [ "transactions" ],
      raw_payload: { "consented_products" => [ "transactions", "liabilities" ] }
    )

    %w[ACCESS_NOT_GRANTED NO_LIABILITY_ACCOUNTS].each do |error_code|
      provider = mock
      snapshot = PlaidItem::AccountsSnapshot.new(@plaid_item, plaid_provider: provider)
      snapshot.expects(:accounts).returns([
        OpenStruct.new(account_id: "123", type: "credit", subtype: "credit card")
      ]).at_least_once
      provider.expects(:get_transactions).returns(
        OpenStruct.new(added: [], modified: [], removed: [], cursor: "test_cursor_1")
      )
      provider.expects(:get_item_liabilities).raises(
        Plaid::ApiError.new(code: 400, response_body: { "error_code" => error_code }.to_json)
      ).once

      assert_difference -> { DebugLogEntry.where(source: "PlaidItem::AccountsSnapshot").count }, 1 do
        assert_nil snapshot.get_account_data("123").liabilities_data
      end
    end
  end

  test "still raises unavailable-liabilities errors once liabilities was added to the item" do
    @plaid_item.update!(available_products: [], billed_products: [ "liabilities" ])

    %w[PRODUCTS_NOT_SUPPORTED ACCESS_NOT_GRANTED NO_LIABILITY_ACCOUNTS].each do |error_code|
      provider = mock
      snapshot = PlaidItem::AccountsSnapshot.new(@plaid_item, plaid_provider: provider)
      snapshot.expects(:accounts).returns([
        OpenStruct.new(account_id: "123", type: "loan", subtype: "student")
      ]).at_least_once
      provider.expects(:get_item_liabilities).raises(
        Plaid::ApiError.new(code: 400, response_body: { "error_code" => error_code }.to_json)
      )

      assert_raises(Plaid::ApiError) { snapshot.get_account_data("123") }
    end
  end

  test "does not fetch liabilities the institution offers but the user did not consent to" do
    # A Depository link consents to transactions and investments only. Plaid
    # still lists liabilities in available_products when the institution
    # offers it, but /liabilities/get then fails with ADDITIONAL_CONSENT_REQUIRED.
    @plaid_item.update!(
      available_products: [ "liabilities" ],
      billed_products: [ "transactions" ],
      raw_payload: { "consented_products" => [ "transactions", "investments" ] }
    )

    @snapshot.expects(:accounts).returns([
      OpenStruct.new(
        account_id: "123",
        type: "credit",
        subtype: "credit card"
      )
    ]).at_least_once

    @plaid_provider.expects(:get_transactions).with(@plaid_item.access_token, next_cursor: nil).returns(
      OpenStruct.new(
        added: [],
        modified: [],
        removed: [],
        cursor: "test_cursor_1"
      )
    ).once
    @plaid_provider.expects(:get_item_investments).never
    @plaid_provider.expects(:get_item_liabilities).never

    @snapshot.get_account_data("123")
  end
end
