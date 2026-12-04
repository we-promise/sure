require "test_helper"

class Zakah::ClassificationTest < ActiveSupport::TestCase
  test "ruling keys by type and kind" do
    assert_equal :depository, Zakah::Classification.ruling_key(accounts(:depository), nil)
    assert_equal :vehicle, Zakah::Classification.ruling_key(accounts(:vehicle), nil)
    assert_equal :crypto, Zakah::Classification.ruling_key(accounts(:crypto), nil)
    accounts(:crypto).accountable.update!(tax_treatment: "tax_deferred")
    assert_equal :crypto, Zakah::Classification.ruling_key(accounts(:crypto), nil)

    investment = accounts(:investment)
    %w[trading long_term_fixed mutual_fund].each do |kind|
      assert_equal kind.to_sym, Zakah::Classification.ruling_key(investment, kind)
    end
    assert_nil Zakah::Classification.ruling_key(investment, "unknown")
    assert_nil Zakah::Classification.ruling_key(investment, nil)

    %w[for_resale not_for_resale].each do |kind|
      assert_equal kind.to_sym, Zakah::Classification.ruling_key(accounts(:property), kind)
    end
    assert_nil Zakah::Classification.ruling_key(accounts(:property), nil)

    %w[savings_gold worn_jewelry].each do |kind|
      assert_equal kind.to_sym, Zakah::Classification.ruling_key(accounts(:other_asset), kind)
    end
    assert_nil Zakah::Classification.ruling_key(accounts(:other_asset), "other")
    assert_nil Zakah::Classification.ruling_key(accounts(:other_asset), nil)

    %i[credit_card loan other_liability].each do |name|
      assert_nil Zakah::Classification.ruling_key(accounts(name), nil)
    end
  end

  test "a retirement plan is a pension whatever its kind" do
    account = pension

    assert_equal :pension, Zakah::Classification.ruling_key(account, "trading")
    assert_equal :pension, Zakah::Classification.ruling_key(account, nil)
  end

  test "the pension list" do
    account = accounts(:investment)
    tax_deferred = Investment::SUBTYPES.select { |_, meta| meta[:tax_treatment] == :tax_deferred }.keys
    exceptions = %w[roth_401k roth_ira nps apy epf]
    pensions = (Investment::SUBTYPES.keys | exceptions).select do |subtype|
      account.accountable.subtype = subtype
      Zakah::Classification.pension?(account)
    end

    assert_empty tax_deferred - pensions
    assert_empty exceptions - pensions
    assert_empty %w[isa tfsa fhsa hsa 529_plan brokerage ppf pea] & pensions
    assert_equal (tax_deferred | exceptions).to_set, pensions.to_set
  end

  test "kind choices" do
    assert_equal %w[trading long_term_fixed mutual_fund unknown], Zakah::Classification.kind_choices(accounts(:investment))
    assert_empty Zakah::Classification.kind_choices(pension)
    assert_equal %w[for_resale not_for_resale], Zakah::Classification.kind_choices(accounts(:property))
    %i[depository crypto credit_card].each do |name|
      assert_empty Zakah::Classification.kind_choices(accounts(name))
    end
  end

  test "every reachable key has a ruling" do
    rulings = Zakah::Madhabs::Islamweb.new.assets
    accounts = Account.where(family: families(:dylan_family)).to_a + [ pension ]

    accounts.each do |account|
      (Zakah::Classification.kind_choices(account) + [ nil ]).each do |kind|
        key = Zakah::Classification.ruling_key(account, kind)
        assert_includes rulings.keys, key if key
      end
    end
  end

  private
    def pension
      accounts(:investment).tap { |account| account.accountable.update!(subtype: "401k") }
    end
end
