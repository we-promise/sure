require "test_helper"

# One test per row of "How Sure accounts map to rules" in docs/zakat/RULES.md.
class Zakat::AccountClassifierTest < ActiveSupport::TestCase
  setup do
    @classifier = Zakat::AccountClassifier.new
  end

  test "depository accounts are cash, counted in full (R2)" do
    %w[checking savings cd money_market hsa cash].each do |subtype|
      account = accounts(:depository)
      account.accountable.subtype = subtype

      assert_result account, treatment: :cash, kind: :asset, percent: 100, rule: "R2"
    end
  end

  test "taxable and freely accessible investments are counted in full (R5)" do
    %w[brokerage isa tfsa roth_ira].each do |subtype|
      account = accounts(:investment)
      account.accountable.subtype = subtype

      assert_result account, treatment: :investment_full, kind: :asset, percent: 100, rule: "R5"
    end
  end

  test "tax-deferred investments are retirement accounts, counted in full by default (R6)" do
    %w[401k ira rrsp sipp pension].each do |subtype|
      account = accounts(:investment)
      account.accountable.subtype = subtype

      assert_result account, treatment: :retirement_accessible, kind: :asset, percent: 100, rule: "R6"
    end
  end

  test "crypto is a trade good (R4)" do
    assert_result accounts(:crypto), treatment: :trade_goods, kind: :asset, percent: 100, rule: "R4"
  end

  test "property held as an investment is rental, exempt, and asks the user to confirm (R7)" do
    %w[investment_property commercial plot agri_land].each do |subtype|
      account = accounts(:property)
      account.accountable.subtype = subtype

      result = assert_result(account, treatment: :rental, kind: :exempt, percent: 0, rule: "R7")
      assert result.needs_review
    end
  end

  test "a home is personal use and exempt (R8)" do
    %w[single_family_home condominium apartment].each do |subtype|
      account = accounts(:property)
      account.accountable.subtype = subtype

      result = assert_result(account, treatment: :personal_use, kind: :exempt, percent: 0, rule: "R8")
      assert_not result.needs_review
    end
  end

  test "a vehicle is personal use and exempt (R8)" do
    assert_result accounts(:vehicle), treatment: :personal_use, kind: :exempt, percent: 0, rule: "R8"
  end

  test "an other asset is not counted until the user classifies it (R9)" do
    account = accounts(:other_asset)
    account.zakat_account_setting.destroy!
    account.reload

    result = assert_result(account, treatment: :exempt, kind: :exempt, percent: 0, rule: "R9")
    assert result.needs_review
    assert_not result.counted?
  end

  test "credit cards and other liabilities are short-term debts (R10)" do
    assert_result accounts(:credit_card), treatment: :debt_short_term, kind: :debt, percent: nil, rule: "R10"
    assert_result accounts(:other_liability), treatment: :debt_short_term, kind: :debt, percent: nil, rule: "R10"
  end

  test "loans are long-term debts (R10)" do
    assert_result accounts(:loan), treatment: :debt_long_term, kind: :debt, percent: nil, rule: "R10"
  end

  test "an explicit setting overrides auto and is marked as the user's choice" do
    result = @classifier.classify(accounts(:other_asset))

    assert_equal [ :gold_silver, :asset, BigDecimal("100"), :user, false ],
                 [ result.treatment, result.kind, result.percent, result.source, result.needs_review ]
  end

  test "an auto setting keeps the default treatment but applies the user's percentage" do
    account = accounts(:investment)
    account.accountable.subtype = "401k"
    account.create_zakat_account_setting!(treatment: "auto", zakatable_percent: 60)

    result = @classifier.classify(account)

    assert_equal [ :retirement_accessible, BigDecimal("60"), :auto ], [ result.treatment, result.percent, result.source ]
  end

  test "a partial investment uses the user's percentage" do
    account = accounts(:investment)
    account.create_zakat_account_setting!(treatment: "investment_partial", zakatable_percent: 30)

    assert_equal BigDecimal("30"), @classifier.classify(account).percent
  end

  test "jewellery follows the family's jewellery rule (R3)" do
    account = accounts(:other_asset)
    account.zakat_account_setting.update!(treatment: "jewelry")
    profile = zakat_profiles(:dylan_family)

    exempt = Zakat::AccountClassifier.new(profile: profile).classify(account)
    assert_equal [ :exempt, BigDecimal("0") ], [ exempt.kind, exempt.percent ]

    profile.update!(jewelry_rule: "zakatable")
    zakatable = Zakat::AccountClassifier.new(profile: profile).classify(account)
    assert_equal [ :asset, BigDecimal("100"), "R3" ], [ zakatable.kind, zakatable.percent, Zakat::Rules.rule_id(zakatable.rule_key) ]
  end

  test "every treatment maps to a rule in RULES.md" do
    (ZakatAccountSetting::TREATMENTS - [ "auto" ]).each do |treatment|
      assert Zakat::Rules.rule_id(Zakat::AccountClassifier::RULE_KEYS.fetch(treatment))
    end
  end

  private
    def assert_result(account, treatment:, kind:, percent:, rule:)
      result = @classifier.classify(account)
      label = "#{account.accountable_type} #{account.subtype}"

      assert_equal treatment, result.treatment, label
      assert_equal kind, result.kind, label
      percent.nil? ? assert_nil(result.percent, label) : assert_equal(BigDecimal(percent.to_s), result.percent, label)
      assert_equal rule, Zakat::Rules.rule_id(result.rule_key), label
      assert_equal :auto, result.source, label
      result
    end
end
