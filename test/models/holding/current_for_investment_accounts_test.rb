require "test_helper"

class Holding::CurrentForInvestmentAccountsTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(
      name: "Investment",
      balance: 2100,
      currency: "USD",
      accountable: Investment.new
    )
  end

  test "returns the latest provider import day while preserving per-security price dates" do
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD")
    account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)

    current_holding = create_holding("AAPL", date: Date.current, account_provider: account_provider)
    stale_holding = create_holding("STALE", date: 1.day.ago.to_date, account_provider: account_provider)
    older_price_current_holding = create_holding("MSFT", date: 1.day.ago.to_date, account_provider: account_provider)
    stale_holding.update_columns(created_at: 2.days.ago, updated_at: 2.days.ago)

    assert_equal [ current_holding.id, older_price_current_holding.id ].sort,
                 described_query.pluck(:id).sort
  end

  test "returns the latest holding per security for a manual account" do
    security = Security.create!(ticker: "AAPL", name: "Apple")
    create_holding_for_security(security, date: 2.days.ago.to_date, qty: 1)
    latest = create_holding_for_security(security, date: Date.current, qty: 2)

    assert_equal [ latest.id ], described_query.pluck(:id)
  end

  test "resolves the latest provider import day per account" do
    other_account = @family.accounts.create!(
      name: "Second investment",
      balance: 100,
      currency: "USD",
      accountable: Investment.new
    )
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    first_provider = AccountProvider.create!(
      account: @account,
      provider: coinstats_item.coinstats_accounts.create!(name: "First", currency: "USD")
    )
    second_provider = AccountProvider.create!(
      account: other_account,
      provider: coinstats_item.coinstats_accounts.create!(name: "Second", currency: "USD")
    )

    current_first = create_holding("AAPL", date: Date.current, account_provider: first_provider)
    stale_first = create_holding("STALE", date: 1.day.ago.to_date, account_provider: first_provider)
    stale_first.update_columns(updated_at: 1.day.ago)

    # The second account last imported yesterday; that day is still its latest.
    current_second = other_account.holdings.create!(
      security: Security.create!(ticker: "MSFT", name: "MSFT"),
      date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD",
      account_provider: second_provider
    )
    current_second.update_columns(updated_at: 1.day.ago)

    relation = Holding::CurrentForInvestmentAccounts.new([ @account.id, other_account.id ]).relation

    assert_equal [ current_first.id, current_second.id ].sort, relation.pluck(:id).sort
  end

  # A list too big for work_mem isn't hashed: every manual row then reads the
  # whole list, and a few hundred thousand imported rows took minutes.
  test "the accounts left out as imported stay a list Postgres can hash" do
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    account_provider = AccountProvider.create!(
      account: @account,
      provider: coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD")
    )
    security = Security.create!(ticker: "AAPL", name: "Apple")
    Holding.insert_all!(5_000.times.map { |day|
      { account_id: @account.id, security_id: security.id, account_provider_id: account_provider.id,
        date: day.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD" }
    })
    connection = Holding.connection
    connection.execute("ANALYZE holdings")
    connection.execute("SET LOCAL work_mem = '64kB'")

    left_out = connection.select_values("EXPLAIN #{described_query.to_sql}").filter_map { |line| line[/NOT \(.*SubPlan.*/] }

    assert_equal 1, left_out.size
    assert_match(/hashed SubPlan/, left_out.first)
  end

  test "selects provider and manual holdings independently when queried together" do
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD")
    account_provider = AccountProvider.create!(account: @account, provider: coinstats_account)
    provider_holding = create_holding("AAPL", date: Date.current, account_provider: account_provider)

    manual_account = create_manual_account
    security = Security.create!(ticker: "MSFT", name: "MSFT")
    create_holding_for_security(security, date: 1.day.ago.to_date, account: manual_account)
    manual_latest = create_holding_for_security(security, date: Date.current, account: manual_account)

    assert_equal [ provider_holding.id, manual_latest.id ].sort,
                 described_query([ @account.id, manual_account.id ]).pluck(:id).sort
  end

  test "excludes foreign-currency holdings for a manual account" do
    security = Security.create!(ticker: "AAPL", name: "Apple")
    usd_holding = create_holding_for_security(security, date: 1.day.ago.to_date)
    create_holding_for_security(security, date: Date.current, currency: "EUR")

    assert_equal [ usd_holding.id ], described_query.pluck(:id)
  end

  test "returns every security of every manual account, each at its own latest date" do
    other_account = create_manual_account
    securities = %w[AAPL MSFT NVDA].map { |ticker| Security.create!(ticker: ticker, name: ticker) }
    latest = [ @account, other_account ].flat_map do |account|
      securities.each_with_index.map do |security, index|
        create_holding_for_security(security, date: (index + 5).days.ago.to_date, account: account)
        create_holding_for_security(security, date: index.days.ago.to_date, account: account)
      end
    end

    assert_equal latest.map(&:id).sort, described_query([ @account.id, other_account.id ]).pluck(:id).sort
  end

  test "a security held only in another currency does not hide a manual account's other securities" do
    foreign, held = %w[AAPL MSFT].map { |ticker| Security.create!(ticker: ticker, name: ticker) }.sort_by(&:id)
    create_holding_for_security(foreign, date: Date.current, currency: "EUR")
    holding = create_holding_for_security(held, date: Date.current)

    assert_equal [ holding.id ], described_query.pluck(:id)
  end

  # The page runs this on every load, and a manual account keeps a row per
  # security per day.
  test "a manual account's history is not read to find its latest rows" do
    security = Security.create!(ticker: "AAPL", name: "Apple")
    Holding.insert_all!(5_000.times.map { |day|
      { account_id: @account.id, security_id: security.id, date: day.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD" }
    })
    connection = Holding.connection
    connection.execute("ANALYZE holdings")
    # A table this small is quicker to read whole than through an index.
    connection.execute("SET LOCAL enable_seqscan = off")

    plan = JSON.parse(connection.select_value("EXPLAIN (ANALYZE, FORMAT JSON) #{described_query.to_sql}"))

    assert_operator holding_rows_read(plan.first["Plan"]), :<, 100
  end

  test "omits a security whose latest holding has zero quantity" do
    security = Security.create!(ticker: "AAPL", name: "Apple")
    create_holding_for_security(security, date: 1.day.ago.to_date, qty: 5)
    create_holding_for_security(security, date: Date.current, qty: 0)

    assert_empty described_query.pluck(:id)
  end

  test "a linked account's calculated rows neither move nor join its latest provider day" do
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    account_provider = AccountProvider.create!(
      account: @account,
      provider: coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD")
    )

    provider_holding = create_holding("AAPL", date: 1.day.ago.to_date, account_provider: account_provider)
    provider_holding.update_columns(updated_at: 1.day.ago)

    # Reverse-calculated history, rewritten today and on the import day respectively.
    create_holding("OLD1", date: 3.days.ago.to_date)
    create_holding("OLD2", date: 3.days.ago.to_date).update_columns(updated_at: 1.day.ago)

    assert_equal [ provider_holding.id ], described_query.pluck(:id)
  end

  private
    # Defaults to the setup account.
    def described_query(account_ids = [ @account.id ])
      Holding::CurrentForInvestmentAccounts.new(account_ids).relation
    end

    # Rows of holdings a query plan read, whether it kept them or not.
    def holding_rows_read(node)
      own = node["Relation Name"] == "holdings" ? (node["Actual Rows"] + node["Rows Removed by Filter"].to_i) * node["Actual Loops"] : 0
      own + Array(node["Plans"]).sum { |child| holding_rows_read(child) }
    end

    # A USD investment account with no provider link.
    def create_manual_account
      @family.accounts.create!(
        name: "Manual investment",
        balance: 1000,
        currency: "USD",
        accountable: Investment.new
      )
    end

    # Creates a new security for ticker, then a holding of it.
    def create_holding(ticker, date:, account_provider: nil)
      security = Security.create!(ticker: ticker, name: ticker)
      create_holding_for_security(security, date: date, account_provider: account_provider)
    end

    # Holding priced at 100, so amount = qty * 100.
    def create_holding_for_security(security, date:, qty: 1, currency: "USD", account: @account, account_provider: nil)
      account.holdings.create!(
        security: security,
        date: date,
        qty: qty,
        price: 100,
        amount: qty * 100,
        currency: currency,
        account_provider: account_provider
      )
    end
end
