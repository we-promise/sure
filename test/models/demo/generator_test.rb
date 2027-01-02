require "test_helper"

class Demo::GeneratorTest < ActiveSupport::TestCase
  setup do
    @family = Family.create!(name: "Demo Family")
    @admin_user = create_user!(@family, "demo-admin@example.com")
  end

  %i[generate_default_data! generate_empty_data! generate_new_user_data!].each do |mode|
    test "#{mode} enables AI and preview features for both demo users without a provider" do
      User.find_by!(email: "user@example.com").update!(email: "existing-user@example.com")
      User.any_instance.stubs(:ai_available?).returns(false)
      generator = Demo::Generator.new(seed: 42)
      %i[create_realistic_categories! create_realistic_accounts! create_realistic_transactions!
         generate_budget_auto_fill! create_sample_rules! generate_goals! create_monitoring_api_key!].each do |step|
        generator.stubs(step)
      end

      generator.public_send(mode, skip_clear: true)

      family = User.find_by!(email: "user@example.com").family
      assert_equal %w[admin member], family.users.order(:role).pluck(:role)
      family.users.each do |user|
        assert user.ai_enabled, "#{user.role} should have AI enabled"
        assert user.show_ai_sidebar?, "#{user.role} should start with the AI sidebar open"
        assert user.preview_features_enabled?, "#{user.role} should have preview access"
      end
    end
  end

  test "default demo data links the public on-chain wallets without reading a chain" do
    # WebMock refuses any request, so this also proves generation stays offline.
    User.find_by!(email: "user@example.com").update!(email: "existing-user@example.com")
    generator = Demo::Generator.new(seed: 42)
    %i[create_realistic_categories! create_realistic_accounts! create_realistic_transactions!
       generate_budget_auto_fill! create_sample_rules! generate_goals! create_monitoring_api_key!].each do |step|
      generator.stubs(step)
    end

    generator.generate_default_data!(skip_clear: true)

    item = User.find_by!(email: "user@example.com").family.onchain_wallet_item
    expected = Demo::Generator::ONCHAIN_DEMO_WALLETS.map { |wallet| [ wallet[:chain], Onchain::Chains.canonical_address(wallet[:chain], wallet[:address]) ] }
    assert_equal expected.sort, item.wallet_keys.sort
    assert_equal %w[BTC ETH SOL USDC USDC USDT USDT], item.onchain_wallet_accounts.pluck(:symbol).sort
    assert item.onchain_wallet_accounts.all? { |row| row.account&.accountable_type == "Crypto" }
    assert_equal 1, item.syncs.count, "the item sync fills in the real balances"
  end

  test "production sample reset includes Wallet in the normal accounts and transactions phases" do
    Rails.stubs(:env).returns(ActiveSupport::EnvironmentInquirer.new("production"))
    generator = Demo::Generator.new(seed: 42)
    stub_non_wallet_activity(generator)
    @family.expects(:sync_later)

    generator.generate_new_user_data_for!(@family, email: @admin_user.email)

    assert_wallet_demo_activity
  end

  test "production default demo includes Wallet in the normal accounts and transactions phases" do
    Rails.stubs(:env).returns(ActiveSupport::EnvironmentInquirer.new("production"))
    generator = Demo::Generator.new(seed: 42)
    generator.stubs(:create_family_and_users!).returns(@family)
    generator.stubs(:create_monitoring_api_key!)
    stub_non_wallet_activity(generator)

    generator.generate_default_data!(skip_clear: true)

    assert_wallet_demo_activity
  end

  test "sample data generates loan payments before its transaction commits" do
    generator = Demo::Generator.new(seed: 42)
    stub_non_loan_activity(generator)
    @family.expects(:sync_later)

    generator.generate_new_user_data_for!(@family, email: @admin_user.email)

    assert_demo_loan_payments
  end

  test "default demo generates loan payments inside a refresh transaction" do
    generator = Demo::Generator.new(seed: 42)
    generator.stubs(:create_family_and_users!).returns(@family)
    generator.stubs(:create_monitoring_api_key!)
    stub_non_loan_activity(generator)

    ActiveRecord::Base.transaction do
      generator.generate_default_data!(skip_clear: true, email: @admin_user.email)
      assert_demo_loan_payments
    end
  end

  test "monitoring api key creation reassigns stale demo monitoring key owned by another user" do
    stale_family = Family.create!(name: "Old Demo Family")
    stale_user = create_user!(stale_family, "old-demo-admin@example.com")
    stale_key = stale_user.api_keys.create!(
      name: "monitoring",
      key: ApiKey::DEMO_MONITORING_KEY,
      scopes: [ "read" ],
      source: "monitoring"
    )

    monitoring_key = Demo::Generator.new.send(:create_monitoring_api_key!, @family)

    assert_equal stale_key.id, monitoring_key.id
    assert_equal @admin_user, monitoring_key.user
    assert_equal "monitoring", monitoring_key.source
    assert_equal [ "read" ], monitoring_key.scopes
    assert_equal 1, ApiKey.where(display_key: ApiKey::DEMO_MONITORING_KEY).count
  end

  test "monitoring api key creation reuses the current admin user's key" do
    existing_key = @admin_user.api_keys.create!(
      name: "monitoring",
      key: ApiKey::DEMO_MONITORING_KEY,
      scopes: [ "read" ],
      source: "monitoring"
    )

    monitoring_key = Demo::Generator.new.send(:create_monitoring_api_key!, @family)

    assert_equal existing_key, monitoring_key
    assert_equal 1, ApiKey.where(display_key: ApiKey::DEMO_MONITORING_KEY).count
  end

  test "sample rules come in groups and are all switched off" do
    generator = Demo::Generator.new(seed: 42)
    generator.send(:create_realistic_categories!, @family)
    existing_rule_ids = @family.rules.ids
    generator.send(:create_sample_rules!, @family)

    rules = @family.rules.where.not(id: existing_rule_ids).ordered.includes(:rule_group, :conditions, :actions).to_a
    assert_equal 5, rules.size
    assert rules.none?(&:active?), "sample rules must stay off until someone switches them on"
    assert_equal [ "Groceries", "Subscriptions" ], @family.rule_groups.order(:name).pluck(:name)
    assert rules.any? { |rule| rule.rule_group.nil? }, "the demo should also show a rule without a group"

    netflix = rules.find { |rule| rule.conditions.first.value == "Netflix" }
    assert_equal "Subscriptions", netflix.rule_group.name
    assert_equal @family.categories.find_by!(name: "Entertainment").id, netflix.actions.first.value

    # Each group's rules sit directly below it, in the order the page shows.
    assert_equal @family.rules.ordered.to_a, Rule::Layout.new(@family).items.flat_map { |item| item.group? ? item.rules : [ item.rule ] }
  end

  # Regression for a `rake demo_data:default` crash: the goal-seeding matrix
  # linked several active goals to the same account as a 100%-whole-account
  # claim each, which violates GoalAccount#whole_account_link_must_be_exclusive
  # the moment the second one tries to save.
  # A budget that expects no income has no income row to show.
  test "the demo budget expects the income the family has been earning" do
    family = families(:empty)
    account = family.accounts.create!(name: "Checking", balance: 0, currency: "USD", accountable: Depository.new, owner: users(:empty))
    pay, food = %w[Salary Food].map { |name| family.categories.create!(name: name, color: "#4da568") }
    (1..3).each do |months|
      date = Date.current.beginning_of_month << months
      { pay => -8_515, food => 600 }.each do |category, amount|
        account.entries.create!(name: category.name, date: date, amount: amount, currency: "USD", entryable: Transaction.new(category: category))
      end
      account.entries.create!(name: "From savings", date: date, amount: -900, currency: "USD", entryable: Transaction.new(kind: "funds_movement"))
    end

    Demo::Generator.new.send(:generate_budget_auto_fill!, family)

    budget = family.budgets.sole
    assert_equal 8_525, budget.expected_income
    assert_equal 600, budget.budgeted_spending
    assert budget.expects_income?

    family.update!(currency: "EUR")
    Demo::Generator.new.send(:generate_budget_auto_fill!, family)
    assert_nil budget.reload.expected_income
  end

  test "generate_goals! seeds the full matrix without raising" do
    @family.update!(currency: "USD")
    @family.accounts.create!(accountable: Depository.new, name: "Primary Checking",
                              currency: @family.currency, balance: 150_000)
    @family.accounts.create!(accountable: Depository.new, name: "Secondary Savings",
                              currency: @family.currency, balance: 10_000)

    assert_difference "@family.goals.count", 9 do
      Demo::Generator.new.send(:generate_goals!, @family)
    end
  end

  test "demo gift cards show their spending and an expiry warning" do
    @family.update!(currency: "USD")
    generator = Demo::Generator.new(seed: 42)
    generator.send(:create_realistic_categories!, @family)
    generator.send(:create_realistic_accounts!, @family)
    generator.send(:generate_gift_card_spending!)

    { "Amazon Gift Card" => [ 100, 37.51 ], "Bookstore Gift Card" => [ 50, 18 ] }.each do |name, (face_value, remaining)|
      account = @family.accounts.find_by!(name: name)
      Sync.create!(syncable: account).perform
      gift_card = account.reload.gift_card

      assert_in_delta remaining, account.balance, 0.001, "#{name} balance"
      assert_equal Money.new(face_value, "USD"), gift_card.initial_amount
      assert_equal Money.new(face_value - remaining, "USD"), gift_card.spent_amount
    end

    assert @family.accounts.find_by!(name: "Bookstore Gift Card").gift_card.expiring_soon?
  end

  # The demo's transfers are recorded ones, not auto-match suggestions. The
  # investment card counts only a confirmed transfer's leg as a flow, so
  # left pending, the quarterly HSA contributions showed as none.
  test "demo transfers are confirmed and count as the HSA's contributions" do
    @family.update!(currency: "USD")
    generator = Demo::Generator.new(seed: 42)
    generator.send(:create_realistic_categories!, @family)
    generator.send(:create_realistic_accounts!, @family)
    generator.send(:generate_additional_savings_transfers!)

    hsa = @family.accounts.find_by!(name: "Fidelity HSA Investment")
    deposits = hsa.entries.where(name: "HSA Contribution")
    assert deposits.any?, "the demo must record HSA contributions, or this asserts nothing"
    assert_equal [ "confirmed" ], Transfer.joins(inflow_transaction: :entry).where(entries: { account_id: hsa.id }).distinct.pluck(:status)

    totals = InvestmentStatement::Totals.new(@family, account_ids: [ hsa.id ], date_range: deposits.minimum(:date)..Date.current).call
    assert_equal(-deposits.sum(:amount), totals[:contributions])
  end

  # The demo family's loans were bare Loan.new records -- no rate, no term, and
  # the mortgage's principal a transaction rather than an opening valuation --
  # so none of them had a schedule to show. The mortgage is adjustable with
  # recorded changes, so the demo shows a schedule re-amortising; the other two
  # are fixed.
  test "demo loans carry the terms and principal a schedule is built from" do
    @family.update!(currency: "USD")
    generator = Demo::Generator.new(seed: 42)
    generator.send(:create_realistic_categories!, @family)
    generator.send(:create_realistic_accounts!, @family)
    generator.send(:generate_major_purchases!)

    mortgage = @family.accounts.find_by!(name: "Home Mortgage").loan
    assert mortgage.variable_rate_type?, "the demo mortgage should be adjustable"
    assert_equal BigDecimal("320000"), mortgage.original_balance.amount
    assert_equal mortgage.start_date, mortgage.origination_date
    assert mortgage.amortization_schedule.re_amortising?,
      "a recorded rate change must move the demo mortgage's repayment"

    # The leverage card reads the loan's down payment; the cash-flow history
    # records the deposit as a transaction. The two must be the same figure.
    checking = generator.instance_variable_get(:@chase_checking)
    deposit = checking.entries.find_by!(name: "Home Down Payment")
    assert_equal deposit.amount, mortgage.down_payment,
      "the mortgage's down payment must match the deposit the demo records"

    [ "Car Loan", "Student Loan" ].each do |name|
      loan = @family.accounts.find_by!(name: name).loan
      assert_not loan.variable_rate_type?, "#{name} should be fixed"
      assert loan.amortization_schedule&.payments&.any?, "#{name} should have a schedule"
    end
  end

  # Owner review of #3474: the demo loans' figures must add up. Each loan pays
  # its own schedule's principal and interest and nothing else moves its
  # balance, so today it owes what its schedule says -- except the student
  # loan, which made one extra payment (2,000, a year ago) and so is ahead of
  # its schedule for a real reason.
  test "demo loans owe what their own schedules say, the student loan ahead by its extra payment" do
    @family.update!(currency: "USD")
    generator = Demo::Generator.new(seed: 42)
    generator.send(:create_realistic_categories!, @family)
    generator.send(:create_realistic_accounts!, @family)
    generator.send(:generate_housing_transactions!)
    generator.send(:generate_transportation_transactions!)
    generator.send(:generate_major_purchases!)
    generator.send(:generate_loan_payments!)
    checking = generator.instance_variable_get(:@chase_checking)
    today = Date.current

    { "Home Mortgage" => 0, "Car Loan" => 0, "Student Loan" => 2_000 }.each do |name, extra|
      account = @family.accounts.find_by!(name: name)
      Sync.create!(syncable: account).perform
      due = account.reload.loan.amortization_schedule.payments.select { |payment| payment.date <= today }
      assert due.any?, "#{name} must have payments due, or this asserts nothing"
      assert_in_delta due.last.ending_balance.amount - extra, account.balance, 0.01,
        "#{name} must owe its schedule's balance today#{" less its extra payment" if extra.positive?}"
    end

    student = @family.accounts.find_by!(name: "Student Loan").loan
    due = student.amortization_schedule.payments.select { |payment| payment.date <= today }
    booked_interest = checking.entries.where(name: "Student Loan Payment Interest").sum(:amount)
    assert_in_delta due.sum { |payment| payment.interest.amount }, booked_interest, 0.01,
      "the interest booked must be the schedule's interest, not a flat figure"
  end

  # What the chart says about the demo loans follows
  # from their balances. The mortgage and the car loan sit on their schedules,
  # so each pays off on time; the student loan is ahead by its extra payment,
  # so it pays off early. None of them is quoted early while it is not ahead.
  test "demo loans project payoffs that match their balances" do
    @family.update!(currency: "USD")
    generator = Demo::Generator.new(seed: 42)
    generator.send(:create_realistic_categories!, @family)
    generator.send(:create_realistic_accounts!, @family)
    generator.send(:generate_housing_transactions!)
    generator.send(:generate_transportation_transactions!)
    generator.send(:generate_major_purchases!)
    generator.send(:generate_loan_payments!)
    today = Date.current

    projections = [ "Home Mortgage", "Car Loan", "Student Loan" ].to_h do |name|
      account = @family.accounts.find_by!(name: name)
      Sync.create!(syncable: account).perform
      [ name, account.reload.loan.payoff_projection(as_of: today) ]
    end

    [ "Home Mortgage", "Car Loan" ].each do |name|
      assert projections[name].converged?, "#{name} is on schedule, so its projection must clear the balance"
      assert_equal 0, projections[name].months_saved, "#{name} is on schedule, so it must pay off on time"
    end
    assert projections["Student Loan"].converged?, "the student loan's projection must clear the balance"
    assert_operator projections["Student Loan"].months_saved, :>, 0,
      "the extra payment must bring the student loan's payoff forward"
  end

  private
    # Keep the actual loan terms, opening valuations and payment generation in
    # the public orchestration. Unrelated history and provider syncs are omitted
    # so this regression tests the transaction boundary without external calls.
    def stub_non_loan_activity(generator)
      %i[load_securities! generate_salary_history! generate_housing_transactions!
         generate_food_transactions! generate_transportation_transactions!
         generate_entertainment_transactions! generate_shopping_transactions!
         generate_healthcare_transactions! generate_travel_transactions!
         generate_personal_care_transactions! generate_investment_transactions!
         generate_transfers_and_payments! generate_regular_expenses!
         generate_legacy_transactions! generate_crypto_and_misc_assets!
         generate_budget_auto_fill! generate_goals! sync_family_accounts!].each do |step|
        generator.stubs(step)
      end
      Demo::FinancekitGenerator.any_instance.stubs(:create_accounts!)
      Demo::FinancekitGenerator.any_instance.stubs(:create_transactions!)
    end

    def assert_demo_loan_payments
      {
        "Home Mortgage" => "Mortgage Payment",
        "Student Loan" => "Student Loan Payment",
        "Car Loan" => "Auto Loan Payment"
      }.each do |name, memo|
        account = @family.accounts.find_by!(name: name)
        due = account.loan.amortization_schedule.payments.select { |payment| payment.date <= Date.current }
        assert due.any?, "#{name} should have payments due"
        payments = account.entries.transactions.where(name: memo)
        assert_equal due.size, payments.count, "#{name} should record every scheduled payment"
        assert_equal(-due.sum { |payment| payment.principal.amount }, payments.sum(:amount))
      end
    end

    # Exercise the actual account/transaction orchestration without generating
    # years of unrelated spending, securities, budgets and goals in each test.
    def stub_non_wallet_activity(generator)
      %i[load_securities! generate_salary_history! generate_housing_transactions!
         generate_food_transactions! generate_transportation_transactions!
         generate_entertainment_transactions! generate_shopping_transactions!
         generate_healthcare_transactions! generate_travel_transactions!
         generate_personal_care_transactions! generate_investment_transactions!
         generate_major_purchases! generate_transfers_and_payments! generate_loan_payments!
         generate_regular_expenses! generate_legacy_transactions! generate_crypto_and_misc_assets!
         generate_budget_auto_fill! generate_goals! sync_family_accounts!].each do |step|
        generator.stubs(step)
      end
    end

    def assert_wallet_demo_activity
      item = @family.financekit_items.find_by!(enrollment_id: Demo::FinancekitGenerator::ENROLLMENT_ID)
      assert_equal [ "Apple Card", "Apple Cash", "Nancy's Apple Cash" ], item.accounts.order(:name).pluck(:name)
      assert item.accounts.all?(&:linked?)
      assert item.accounts.all? { |account| account.entries.exists? }
      assert item.last_imported_at
      card = item.accounts.find_by!(name: "Apple Card")
      checking = @family.accounts.find_by!(name: "Chase Premier Checking")
      assert_equal checking, card.entries.find_by!(name: "Apple Card Payment").entryable.transfer.from_account
      assert item.accounts.find_by!(name: "Apple Cash").entries.exists?(name: "Apple Card Daily Cash")
      assert item.accounts.find_by!(name: "Nancy's Apple Cash").entries.exists?(name: "Movie Theater")
      assert_not @family.accounts.exists?(name: "Wallet Demo Checking")
    end

    def create_user!(family, email)
      family.users.create!(
        first_name: "Demo",
        last_name: "Admin",
        email: email,
        password: "Password123!",
        role: :admin,
        onboarded_at: Time.current,
        ai_enabled: true,
        show_sidebar: true,
        show_ai_sidebar: true,
        ui_layout: :dashboard
      )
    end
end
