require "test_helper"

# The balance sign is the highest-stakes mapping here. Sure stores a liability as a
# POSITIVE amount owed and subtracts it from net worth; GoCardless follows the bank's
# convention where a card you owe money on reports NEGATIVE. The stored balance keeps the
# bank's sign; balance_for applies Sure's from the account type the user chose. Against two real NatWest cards this read +£18,759 instead of
# -£12,088: still a plausible-looking number, which is what makes it dangerous.
class GocardlessAccountTest < ActiveSupport::TestCase
  setup do
    @account = GocardlessAccount.allocate
  end

  test "maps ISO 20022 cash account types to accountable types" do
    assert_equal "CreditCard", GocardlessAccount.accountable_type_for("CARD")
    assert_equal "Depository", GocardlessAccount.accountable_type_for("CACC")
    assert_equal "Depository", GocardlessAccount.accountable_type_for("SVGS")
    assert_equal "Loan", GocardlessAccount.accountable_type_for("LOAN")
  end

  test "is case insensitive about the cash account type" do
    assert_equal "CreditCard", GocardlessAccount.accountable_type_for("card")
  end

  test "returns nil for an unknown cash account type so the caller can fall back" do
    assert_nil GocardlessAccount.accountable_type_for("WHAT")
    assert_nil GocardlessAccount.accountable_type_for(nil)
  end

  test "negates a card balance so money owed becomes a positive liability" do
    assert_equal BigDecimal("7863.92"), account_with_balance("-7863.92").balance_for("CreditCard")
  end

  test "leaves a current account balance untouched" do
    assert_equal BigDecimal("3335.71"), account_with_balance("3335.71").balance_for("Depository")
  end

  test "a card in credit becomes a negative liability rather than more debt" do
    # Negating, not taking the absolute value: an overpaid card reports positive and
    # genuinely reduces what is owed.
    assert_equal BigDecimal("-50.00"), account_with_balance("50.00").balance_for("CreditCard")
  end

  test "the sign follows the type the user chose, not the bank's ISO code" do
    # A LOAN-coded account set up as Depository stays an asset at the bank's sign...
    loan = account_with_balance("-10000.00", account_type: "LOAN")
    assert_equal BigDecimal("-10000.00"), loan.balance_for("Depository")
    # ...and a card the bank codes CACC, set up as CreditCard, is negated into debt.
    card = account_with_balance("-250.00", account_type: "CACC")
    assert_equal BigDecimal("250.00"), card.balance_for("CreditCard")
  end

  test "prefers booked balances over available ones" do
    balances = [
      { "balanceType" => "interimAvailable", "balanceAmount" => { "amount" => "92.50" } },
      { "balanceType" => "closingBooked", "balanceAmount" => { "amount" => "100.00" } }
    ]

    assert_equal BigDecimal("100.0"), @account.send(:extract_balance, balances)
  end

  test "ignores a balance that includes the credit limit or overdraft" do
    # £100 held with a £1,000 overdraft: the limit-inclusive figure would sync as £1,100.
    balances = [
      { "balanceType" => "interimAvailable", "creditLimitIncluded" => true, "balanceAmount" => { "amount" => "1100.00" } },
      { "balanceType" => "interimAvailable", "creditLimitIncluded" => false, "balanceAmount" => { "amount" => "100.00" } }
    ]

    assert_equal BigDecimal("100.0"), @account.send(:extract_balance, balances)
  end

  test "reports no balance when only limit-inclusive figures are returned" do
    balances = [ { "balanceType" => "closingBooked", "creditLimitIncluded" => "true", "balanceAmount" => { "amount" => "1100.00" } } ]

    assert_nil @account.send(:extract_balance, balances)
  end

  test "falls back to the first balance when no preferred type is present" do
    balances = [ { "balanceType" => "somethingElse", "balanceAmount" => { "amount" => "7.00" } }.with_indifferent_access ]

    assert_equal BigDecimal("7.0"), @account.send(:extract_balance, balances)
  end

  private

    def account_with_balance(amount, account_type: nil)
      GocardlessAccount.new(current_balance: BigDecimal(amount), account_type: account_type)
    end
end
