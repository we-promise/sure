require "test_helper"

# Runs the assistant's finance tools against one small family whose figures are
# worked out by hand below, so a wrong number fails here rather than in a reply.
#
# Family currency USD, today is 2026-04-15.
#
#   Balances                           USD
#     Checking          4,200.00 USD   4,200.00
#     Savings           1,000.00 EUR   1,100.00   at today's rate, 1.10
#     Card (liability)    650.00 USD     650.00
#     Left out            9,999.00 USD      -     excluded from reports
#   Assets 5,300.00, liabilities 650.00, net worth 4,650.00
#
#   March 2026
#     Salary            3,000.00 USD   income
#     Supermarket         412.37 USD   expense
#     Boulangerie          50.00 EUR   expense, 60.00 at the rate of the day, 1.20
#   Income 3,000.00, expenses 472.37, net 2,527.63
#
# The other rows are distractors. Each belongs outside March's spend for one
# reason, and the "the fixture would expose..." tests remove that reason to prove
# the row can move the total.
class Assistant::Function::GroundTruthTest < ActiveSupport::TestCase
  include EntriesTestHelper

  MARCH = { "start_date" => "2026-03-01", "end_date" => "2026-03-31" }.freeze
  MARCH_EXPENSES = "$472.37"

  setup do
    travel_to Time.zone.local(2026, 4, 15, 12)

    @family = Family.create!(name: "Ground truth", currency: "USD")
    @user = @family.users.create!(
      first_name: "Gale", last_name: "Truth", email: "ground-truth@example.com",
      password: user_password_test, role: :admin
    )

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 3, 12), rate: 1.20)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 4, 15), rate: 1.10)

    @checking = create_account("Checking", 4_200)
    @savings = create_account("Savings", 1_000, currency: "EUR")
    @card = create_account("Card", 650, accountable: CreditCard.new)
    @left_out = create_account("Left out", 9_999, exclude_from_reports: true)

    @groceries = @family.categories.create!(name: "Groceries", color: "#4da568")

    create_transaction(account: @checking, name: "Salary", amount: -3_000, date: Date.new(2026, 3, 1))
    create_transaction(account: @checking, name: "Supermarket", amount: 412.37, date: Date.new(2026, 3, 10), category: @groceries)
    create_transaction(account: @savings, name: "Boulangerie", amount: 50, currency: "EUR", date: Date.new(2026, 3, 12), category: @groceries)

    create_transaction(account: @checking, name: "February rent", amount: 1_000, date: Date.new(2026, 2, 28))
    create_transaction(account: @checking, name: "April shop", amount: 45, date: Date.new(2026, 4, 1))
    create_transaction(account: @checking, name: "Booked ahead", amount: 99, date: Date.new(2026, 4, 20))
    create_transaction(account: @checking, name: "Move to savings", amount: 500, date: Date.new(2026, 3, 15), kind: "funds_movement")
    create_transaction(account: @checking, name: "Card payment", amount: 300, date: Date.new(2026, 3, 20), kind: "cc_payment")
    create_transaction(account: @checking, name: "Reimbursed", amount: 88, date: Date.new(2026, 3, 21), excluded: true)
    create_transaction(account: @left_out, name: "Business", amount: 700, date: Date.new(2026, 3, 22))
  end

  test "income, spend and net for March" do
    result = income_statement(MARCH)

    assert_equal "$3,000.00", result[:income][:total]
    assert_equal MARCH_EXPENSES, result[:expense][:total]
    assert_equal "$2,527.63", result[:insights][:net_income]
    # 2,527.63 / 3,000.00
    assert_match(/\A84\.25/, result[:insights][:savings_rate])

    groceries = result[:expense][:by_category].find { |row| row[:name] == "Groceries" }
    assert_equal MARCH_EXPENSES, groceries[:total], "the euro purchase belongs in its category at that day's rate"
  end

  test "months add up to the figures of each month asked for alone" do
    result = income_statement("start_date" => "2026-02-01", "end_date" => "2026-04-30", "group_by" => "month")

    assert_equal [
      [ "$0.00", "$1,000.00", "-$1,000.00" ],
      [ "$3,000.00", MARCH_EXPENSES, "$2,527.63" ],
      [ "$0.00", "$45.00", "-$45.00" ]
    ], result[:monthly_series].map { |month| month.values_at(:income, :expenses, :net) }
    # 1,000.00 + 472.37 + 45.00; the entry booked for 20 April has not happened yet
    assert_equal "$1,517.37", result[:expense][:total]
  end

  test "the previous period is the equal-length window before March" do
    previous = income_statement(MARCH.merge("compare_previous_period" => true))[:previous_period]

    assert_equal [ Date.new(2026, 1, 29), Date.new(2026, 2, 28) ], previous.values_at(:start_date, :end_date)
    assert_equal "$1,000.00", previous[:expenses]
    # 472.37 - 1,000.00, and that over 1,000.00
    assert_equal({ amount: "-$527.63", percent: -52.8 }, previous[:expenses_change])
    assert_nil previous[:income_change][:percent], "a change from zero income has no percentage"
  end

  test "transaction totals for March match the income statement" do
    result = transactions(MARCH)

    assert_equal "$3,000.00", result[:total_income]
    assert_equal result[:total_income], income_statement(MARCH)[:income][:total]

    # The transaction list also covers the account left out of reports: 472.37 + 700.00
    assert_equal "$1,172.37", result[:total_expenses]
    in_reports = transactions(MARCH.merge("accounts" => %w[Checking Savings Card]))
    assert_equal MARCH_EXPENSES, in_reports[:total_expenses]

    boulangerie = result[:transactions].find { |row| row[:name] == "Boulangerie" }
    assert_equal [ 50, "EUR", "€50.00" ], boulangerie.values_at(:amount, :currency, :formatted_amount)
  end

  test "net worth and what it is made of" do
    result = balance_sheet

    assert_equal "$5,300.00", result[:assets][:current]
    assert_equal "$650.00", result[:liabilities][:current]
    assert_equal "$4,650.00", result[:net_worth][:current]
    # 650.00 / 5,300.00
    assert_equal "12%", result[:insights][:debt_to_asset_ratio]
  end

  # Without these a row could be ignored by accident, and the tests above would
  # pass whatever the tools did with it.
  {
    "a transfer counted as spend"       => [ "$972.37", -> { entry("Move to savings").transaction.update!(kind: "standard") } ],
    "a card payment counted as spend"   => [ "$772.37", -> { entry("Card payment").transaction.update!(kind: "standard") } ],
    "an excluded entry counted"         => [ "$560.37", -> { entry("Reimbursed").update!(excluded: false) } ],
    "a left-out account counted"        => [ "$1,172.37", -> { @left_out.update!(exclude_from_reports: false) } ],
    "the day before the period counted" => [ "$1,472.37", -> { entry("February rent").update!(date: Date.new(2026, 3, 1)) } ],
    "the day after the period counted"  => [ "$517.37", -> { entry("April shop").update!(date: Date.new(2026, 3, 31)) } ],
    "euros counted as dollars"          => [ "$462.37", -> { entry("Boulangerie").update!(currency: "USD") } ],
    "euros converted at today's rate"   => [ "$467.37", -> { ExchangeRate.find_by!(from_currency: "EUR", date: "2026-03-12").destroy! } ]
  }.each do |mistake, (wrong_total, make_it_so)|
    test "the fixture would expose #{mistake}" do
      instance_exec(&make_it_so)

      assert_equal wrong_total, income_statement(MARCH)[:expense][:total]
    end
  end

  test "another family's accounts and spending change nothing" do
    neighbour = families(:empty)
    account = neighbour.accounts.create!(name: "Checking", balance: 70_000, currency: "USD", accountable: Depository.new)
    create_transaction(account: account, name: "Supermarket", amount: 808, date: Date.new(2026, 3, 10))
    neighbour_tool = Assistant::Function::GetIncomeStatement.new(users(:empty))
    assert_equal "$808.00", neighbour_tool.call(MARCH)[:expense][:total], "the neighbour's own answer has to contain it"

    assert_equal MARCH_EXPENSES, income_statement(MARCH)[:expense][:total]
    assert_equal "$4,650.00", balance_sheet[:net_worth][:current]
    assert_equal 1, transactions(MARCH.merge("search" => "Supermarket"))[:total_results]

    refused = income_statement(MARCH.merge("account_ids" => [ account.id ]))
    assert_equal "unknown_account_ids", refused[:error]
    assert_not refused.key?(:expense)
  end

  # Converted totals leave out an amount whose currency has no stored rate. The
  # app's pages warn about that; a tool that says nothing hands the model a
  # partial total to present as the whole one.
  test "a total that leaves out a currency with no rate names that currency" do
    won = create_account("Seoul", 5_000_000, currency: "KRW")
    create_transaction(account: won, name: "Seoul rent", amount: 900_000, currency: "KRW", date: Date.new(2026, 3, 5), category: @groceries)
    create_holding(create_account("Broker", 0, currency: "KRW", accountable: Investment.new), amount: 70_000, currency: "KRW")

    {
      "get_balance_sheet" => balance_sheet,
      "get_income_statement" => income_statement(MARCH),
      "get_income_statement for one account" => income_statement(MARCH.merge("account_ids" => [ won.id ])),
      "get_transactions" => transactions(MARCH),
      "get_holdings" => holdings,
      "get_budget" => budget("2026-03")[:months].sole
    }.each do |tool, result|
      assert_equal [ "KRW" ], result.dig(:missing_exchange_rates, :currencies), "#{tool} said nothing about the won it left out"
    end

    # The figures themselves stay what they are without the won.
    assert_equal "$4,650.00", balance_sheet[:net_worth][:current]
    assert_equal MARCH_EXPENSES, income_statement(MARCH)[:expense][:total]
  end

  test "the previous period reports its own missing currencies" do
    won = create_account("Seoul", 0, currency: "KRW")
    create_transaction(account: won, name: "Seoul rent", amount: 900_000, currency: "KRW", date: Date.new(2026, 2, 10))

    result = income_statement(MARCH.merge("compare_previous_period" => true))

    assert_not result.key?(:missing_exchange_rates), "nothing in March needed the won"
    assert_equal [ "KRW" ], result[:previous_period].dig(:missing_exchange_rates, :currencies)
  end

  test "a complete total carries no missing currency note" do
    won = create_account("Seoul", 5_000_000, currency: "KRW", exclude_from_reports: true)
    create_transaction(account: won, name: "Seoul rent", amount: 900_000, currency: "KRW", date: Date.new(2026, 3, 5))
    create_transaction(account: @checking, name: "Won move", amount: 1_000, currency: "KRW", date: Date.new(2026, 3, 6), kind: "funds_movement")
    create_transaction(account: @checking, name: "Won refund", amount: 1_000, currency: "KRW", date: Date.new(2026, 3, 6), excluded: true)

    [ balance_sheet, income_statement(MARCH), transactions(MARCH.merge("accounts" => [ "Checking" ])), holdings, budget("2026-03")[:months].sole ].each do |result|
      assert_not result.key?(:missing_exchange_rates)
    end

    ExchangeRate.create!(from_currency: "KRW", to_currency: "USD", date: Date.new(2026, 3, 1), rate: 0.001)
    won.update!(exclude_from_reports: false)

    # 472.37 + 900.00
    assert_equal "$1,372.37", income_statement(MARCH)[:expense][:total]
    # 4,650.00 + 5,000.00
    assert_equal "$9,650.00", balance_sheet[:net_worth][:current]
    assert_not balance_sheet.key?(:missing_exchange_rates)
    assert_not income_statement(MARCH).key?(:missing_exchange_rates)
  end

  test "a currency is not named to a member who cannot see its account" do
    create_account("Seoul", 5_000_000, currency: "KRW")
    member = @family.users.create!(first_name: "Mem", last_name: "Ber", email: "ground-truth-member@example.com", password: user_password_test, role: :member)
    @family.accounts.where(name: "Seoul").sole.account_shares.where(user: member).destroy_all

    assert Assistant::Function::GetBalanceSheet.new(asker).call.key?(:missing_exchange_rates), "its owner is told"
    assert_not Assistant::Function::GetBalanceSheet.new(member).call.key?(:missing_exchange_rates)
  end

  # A failed call must come back as an error with no figures in it. A zero would
  # reach the user as "you spent nothing".
  {
    "a date that does not exist" => [ "get_income_statement", { "start_date" => "2026-02-30", "end_date" => "2026-03-31" } ],
    "a reversed range" => [ "get_income_statement", { "start_date" => "2026-03-31", "end_date" => "2026-03-01" } ],
    "a missing date" => [ "get_income_statement", { "start_date" => "2026-03-01" } ],
    "a reversed history range" => [ "get_balance_sheet", { "start_date" => "2026-03-31", "end_date" => "2026-03-01" } ],
    "a filter the tool does not have" => [ "get_transactions", { "month" => "2026-03" } ],
    "a transaction date that does not exist" => [ "get_transactions", { "start_date" => "2026-02-30" } ]
  }.each do |problem, (tool, args)|
    test "#{tool} with #{problem} is an error and not a zero" do
      result = call_like_the_model(tool, args)

      assert result["error"].present?, "expected an error, got #{result}"
      assert_empty result.keys & %w[income expense net_worth transactions total_income total_expenses]
    end
  end

  private
    def create_account(name, balance, currency: "USD", accountable: Depository.new, **attributes)
      @family.accounts.create!(name: name, balance: balance, currency: currency, accountable: accountable, owner: @user, **attributes)
    end

    def entry(name)
      @family.entries.find_by!(name: name)
    end

    # Loaded again for each call, as each chat turn does, because a family
    # keeps the balance sheet it built.
    def asker
      User.find(@user.id)
    end

    def income_statement(args)
      Assistant::Function::GetIncomeStatement.new(asker).call(args)
    end

    def balance_sheet
      Assistant::Function::GetBalanceSheet.new(asker).call
    end

    def transactions(args)
      Assistant::Function::GetTransactions.new(asker).call(args)
    end

    def holdings
      Assistant::Function::GetHoldings.new(asker).call
    end

    def budget(month)
      Assistant::Function::GetBudget.new(asker).call("month" => month)
    end

    def create_holding(account, amount:, currency:)
      security = Security.create!(ticker: "GT#{SecureRandom.hex(2)}", name: "Ground Truth Fund")
      account.holdings.create!(security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: currency)
    end

    # The path a chat turn takes: JSON arguments in, stored result out.
    def call_like_the_model(tool, args)
      request = Provider::LlmConcept::ChatFunctionRequest.new(
        id: "1", call_id: "1", function_name: tool, function_args: args.to_json
      )
      caller = Assistant::FunctionToolCaller.new(Assistant.function_classes.map { |fn| fn.new(asker) })

      caller.fulfill_requests([ request ]).first.function_result.as_json
    end
end
