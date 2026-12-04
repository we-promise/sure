require "test_helper"

class Zakat::Madhhab::Hanafi::AccountRulesTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: {})
    @settings = Zakat::Settings.new(@user)
    @rules = Zakat::Madhhab::Hanafi::AccountRules.new(@settings)
  end

  test "every rule has evidence and every needs_answer line has a question_key" do
    Zakat::Madhhab::Hanafi::AccountRules::RULES.each do |rule|
      assert rule[:evidence].present?, rule.inspect
      rule[:lines].select { |line| line[:treatment] == :needs_answer }.each do |line|
        assert line[:question_key].present?, rule.inspect
      end
    end
  end

  test "the last rule matches any account" do
    assert_equal [ :lines, :evidence ], Zakat::Madhhab::Hanafi::AccountRules::RULES.last.keys
  end

  test "the Hanafi rule set classifies through these rules" do
    account = create_account(Depository, subtype: "cash", balance: 500)

    assert_equal @rules.classify(account), Zakat::Madhhab.for("hanafi").classify(account, settings: @settings)
  end

  test "rule 1: cash and checking deposits are zakatable at their balance" do
    %w[cash checking].each do |subtype|
      line = only_line(create_account(Depository, subtype: subtype, balance: 1200))

      assert_equal :zakatable, line.treatment
      assert_equal Money.new(1200, "USD"), line.amount
      assert_equal "Account types: Depository cash/checking", line.evidence
    end
  end

  test "rule 2: other deposits need an answer, including a blank subtype" do
    [ "savings", "cd", "money_market", nil ].each do |subtype|
      line = only_line(create_account(Depository, subtype: subtype, balance: 1200))

      assert_equal :needs_answer, line.treatment
      assert_equal :islamic_or_conventional, line.question_key
      assert_nil line.amount
    end
  end

  test "rule 3: a gold investment account is zakatable at its balance" do
    line = only_line(create_account(Investment, subtype: "gold", balance: 3000, cash_balance: 0))

    assert_equal :zakatable, line.treatment
    assert_equal Money.new(3000, "USD"), line.amount
  end

  test "rule 4: other investments split into cash, precious metal and the rest" do
    account = create_account(Investment, subtype: "brokerage", balance: 10_000, cash_balance: 1000)
    create_holding(account, sub_class: "precious_metal", amount: 4000)
    create_holding(account, sub_class: "stock", amount: 3000)
    create_holding(account, sub_class: "etf", amount: 2000)

    lines = @rules.classify(account)

    assert_equal [ :zakatable, :zakatable, :needs_answer ], lines.map(&:treatment)
    assert_equal [ 1000, 4000, 5000 ], lines.map { |line| line.amount.amount }
    assert_equal :holding_intent, lines.last.question_key
    assert_equal [ "Securities: cash, precious_metal" ], lines.map(&:evidence).uniq
    assert_equal 3, lines.map(&:label).uniq.size
  end

  test "rule 4: parts with a zero amount are left out" do
    account = create_account(Investment, subtype: "brokerage", balance: 2000, cash_balance: 0)
    create_holding(account, sub_class: "stock", amount: 2000)

    lines = @rules.classify(account)

    assert_equal [ :needs_answer ], lines.map(&:treatment)
    assert_equal Money.new(2000, "USD"), lines.first.amount
  end

  test "rule 4: a holding with no exchange rate needs an answer instead of counting" do
    account = create_account(Investment, subtype: "brokerage", balance: 5000, cash_balance: 0)
    gold = create_holding(account, sub_class: "precious_metal", amount: 3000)
    foreign = create_holding(account, sub_class: "precious_metal", amount: 100, currency: "EUR")
    account.stubs(:current_holdings).returns(Holding.where(id: [ gold.id, foreign.id ]))

    lines = @rules.classify(account)
    missing = lines.find { |line| line.reason == :missing_exchange_rate }

    assert_equal Money.new(3000, "USD"), lines.first.amount
    assert_equal :needs_answer, missing.treatment
    assert_equal :missing_exchange_rate, missing.question_key
    assert_equal Money.new(100, "EUR"), missing.amount
  end

  test "rule 4: a holding in another currency is converted to the account currency" do
    account = create_account(Investment, subtype: "brokerage", balance: 5000, cash_balance: 0)
    foreign = create_holding(account, sub_class: "precious_metal", amount: 100, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: foreign.date, rate: 1.2)
    account.stubs(:current_holdings).returns(Holding.where(id: foreign.id))

    assert_equal Money.new(120, "USD"), @rules.classify(account).first.amount
  end

  test "rule 5: crypto counts cash and asks about the holdings" do
    account = create_account(Crypto, balance: 6000, cash_balance: 500)
    create_holding(account, sub_class: "cryptocurrency", amount: 5500)

    lines = @rules.classify(account)

    assert_equal [ :zakatable, :needs_answer ], lines.map(&:treatment)
    assert_equal [ 500, 5500 ], lines.map { |line| line.amount.amount }
    assert_equal :crypto_ruling, lines.last.question_key
  end

  test "rule 5: a crypto wallet without holdings records still shows its value" do
    account = create_account(Crypto, balance: 4000, cash_balance: 0)

    line = only_line(account)

    assert_equal :needs_answer, line.treatment
    assert_equal Money.new(4000, "USD"), line.amount
  end

  test "rule 6: an other asset marked gold or silver is zakatable" do
    %w[gold silver].each do |metal|
      account = create_account(OtherAsset, balance: 8000)
      @settings.update!(accounts: { account.id => { metal: metal } })

      line = only_line(account)

      assert_equal :zakatable, line.treatment
      assert_equal Money.new(8000, "USD"), line.amount
    end
  end

  test "rule 7: an unmarked other asset needs an answer" do
    line = only_line(create_account(OtherAsset, balance: 8000))

    assert_equal :needs_answer, line.treatment
    assert_equal :other_asset_kind, line.question_key
  end

  test "rules 8 and 9: property and vehicles are exempt as personal use" do
    [ Property, Vehicle ].each do |type|
      line = only_line(create_account(type, balance: 40_000))

      assert_equal :exempt, line.treatment
      assert_equal :personal_use_assumed, line.reason
      assert_equal "Bukhari 1464", line.evidence
    end
  end

  test "rules 10 and 11: credit cards and other liabilities are deductible at the positive balance" do
    [ CreditCard, OtherLiability ].each do |type|
      line = only_line(create_account(type, balance: 3000))

      assert_equal :deductible, line.treatment
      assert_equal Money.new(3000, "USD"), line.amount
      assert line.amount.positive?
    end
  end

  test "rule 12: loans need an answer" do
    line = only_line(create_account(Loan, balance: 100_000))

    assert_equal :needs_answer, line.treatment
    assert_equal :loan_deduction, line.question_key
  end

  test "rule 13: an account type with no rule needs an answer" do
    account = create_account(Depository, subtype: "cash", balance: 10)
    account.stubs(:accountable_type).returns("Unknown")

    line = only_line(account)

    assert_equal :needs_answer, line.treatment
    assert_equal :unknown_account_type, line.question_key
  end

  test "the first matching rule wins" do
    account = create_account(OtherAsset, balance: 500)
    @settings.update!(accounts: { account.id => { metal: "gold" } })

    assert_equal :zakatable, only_line(account).treatment
  end

  test "lines in the account currency are not converted" do
    line = only_line(create_account(Depository, subtype: "checking", balance: 900, currency: "ILS"))

    assert_equal Money.new(900, "ILS"), line.amount
  end

  test "accounts excluded from reports are still counted, with a reason" do
    account = create_account(Depository, subtype: "checking", balance: 700, exclude_from_reports: true)

    line = only_line(account)

    assert_equal :zakatable, line.treatment
    assert_equal :excluded_from_reports, line.reason
  end

  private
    def only_line(account)
      lines = @rules.classify(account)
      assert_equal 1, lines.size, lines.inspect
      lines.first
    end

    def create_account(type, balance:, subtype: nil, cash_balance: nil, currency: "USD", exclude_from_reports: false)
      accountable = type.new
      accountable.subtype = subtype if subtype
      attrs = {
        family: @user.family, owner: @user, name: "#{type.name} #{SecureRandom.hex(3)}",
        balance: balance, currency: currency, accountable: accountable, exclude_from_reports: exclude_from_reports
      }
      attrs[:cash_balance] = cash_balance if cash_balance
      Account.create!(attrs)
    end

    def create_holding(account, sub_class:, amount:, currency: account.currency)
      security = Security.create!(ticker: "Z#{SecureRandom.hex(3).upcase}", name: "#{sub_class} security", asset_sub_class: sub_class)
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: currency)
    end
end
