require "test_helper"

class CreditCard::AnnualFeeDetectorTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:credit_card)
    @card = @account.credit_card
    @card.update!(annual_fee: nil, annual_fee_month: nil, annual_fee_day: nil)
  end

  test "takes the largest fee charge of the last year as the renewal" do
    charge("Membership Fee", 75, Date.new(2026, 2, 20))
    charge("RENEWAL MEMBERSHIP FEE", 450, Date.new(2026, 9, 8))
    charge("WAREHOUSE CLUB *ANNUAL RENEWAL", 60, Date.new(2026, 9, 1))

    result = CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).apply!

    assert_equal 450, result.amount
    assert_equal 450, @card.reload.annual_fee
    assert_equal [ 9, 8 ], [ @card.annual_fee_month, @card.annual_fee_day ]
  end

  test "a fee refunded soon after is treated as waived" do
    charge("Annual Membership Fee", 200, Date.new(2026, 7, 3))
    charge("Annual Fee Refund", -200, Date.new(2026, 8, 10))

    result = CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).apply!

    assert result.refunded
    assert_nil @card.reload.annual_fee
    assert_equal 7, @card.annual_fee_month
  end

  test "keeps what the user already entered" do
    @card.update!(annual_fee: 300, annual_fee_month: 6, annual_fee_day: 5)
    charge("Annual Fee", 250, Date.new(2026, 6, 20))

    CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).apply!

    assert_equal [ 300, 6, 5 ], [ @card.reload.annual_fee, @card.annual_fee_month, @card.annual_fee_day ]
  end

  test "a charge named after the card is not mistaken for a refund" do
    charge("CREDIT CARD ANNUAL FEE", 140, Date.new(2026, 5, 2))

    assert_equal 140, CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect.amount
  end

  test "a refund that doesn't repeat the fee wording still counts" do
    charge("Annual Membership Fee", 200, Date.new(2026, 7, 3))
    charge("Fee Refund", -200, Date.new(2026, 7, 20))

    assert CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect.refunded
  end

  test "fills in only the missing part of the date" do
    @card.update!(annual_fee_month: 6, annual_fee_day: nil)
    charge("Annual Fee", 250, Date.new(2026, 9, 8))

    CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).apply!

    assert_equal [ 6, 8 ], [ @card.reload.annual_fee_month, @card.annual_fee_day ]
  end

  test "ignores fee charges in another currency" do
    @account.entries.create!(name: "Annual Fee", amount: 100, currency: "EUR", date: Date.new(2026, 9, 8), entryable: Transaction.new)

    assert_nil CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect
  end

  test "ignores charges older than about 13 months" do
    charge("Annual Fee", 80, Date.new(2024, 1, 1))

    assert_nil CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect
  end

  test "a waived charge doesn't hide a later fee that stuck" do
    charge("Annual Fee", 550, Date.new(2025, 11, 20))
    charge("Annual Fee Refund", -550, Date.new(2025, 12, 5))
    charge("Annual Fee", 95, Date.new(2026, 11, 15))

    result = CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).apply!

    assert_not result.refunded
    assert_equal [ 95, 11, 15 ], [ @card.reload.annual_fee, @card.annual_fee_month, @card.annual_fee_day ]
  end

  test "a refund of a different fee doesn't waive the annual fee" do
    charge("Annual Fee", 95, Date.new(2026, 7, 3))
    charge("Late Fee Refund", -50, Date.new(2026, 7, 20))

    assert_not CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect.refunded
  end

  test "a card perk named after another fee doesn't waive the annual fee" do
    charge("Annual Fee", 95, Date.new(2026, 7, 3))
    charge("Airline Fee Credit", -100, Date.new(2026, 7, 20))
    charge("GLOBAL ENTRY FEE CREDIT", -120, Date.new(2026, 8, 1))

    assert_not CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect.refunded
  end

  test "one refund waives only the fee it matches" do
    charge("Annual Fee", 95, Date.new(2026, 8, 1))
    charge("Annual Fee", 150, Date.new(2026, 9, 1))
    charge("Annual Fee Refund", -150, Date.new(2026, 9, 5))

    result = CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).apply!

    assert_not result.refunded
    assert_equal [ 95, 8, 1 ], [ @card.reload.annual_fee, @card.annual_fee_month, @card.annual_fee_day ]
  end

  test "two equal fees each need their own refund" do
    2.times { charge("Renewal Membership Fee", 175, Date.new(2026, 9, 10)) }
    charge("Adjust Membership Fee", -175, Date.new(2026, 9, 30))
    assert_not CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect.refunded

    charge("Adjust Membership Fee", -175, Date.new(2026, 9, 30))
    assert CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect.refunded
  end

  test "a split fee counts once, so one refund waives it" do
    fee = charge("Annual Fee", 95, Date.new(2026, 8, 1))
    fee.split!([ { name: "Annual Fee", amount: 60 }, { name: "Annual Fee", amount: 35 } ])
    assert_equal 95, detect.amount

    charge("Annual Fee Refund", -95, Date.new(2026, 8, 20))
    assert detect.refunded
  end

  test "a split refund waives one fee, not one for each part" do
    charge("Annual Fee", 90, Date.new(2026, 8, 1))
    refund = charge("Annual Fee Refund", -90, Date.new(2026, 8, 20))
    refund.split!([ { name: "Annual Fee Refund", amount: -45 }, { name: "Annual Fee Refund", amount: -45 } ])
    assert detect.refunded

    charge("Annual Fee", 90, Date.new(2026, 8, 1))
    assert_not detect.refunded
  end

  test "an excluded duplicate of a waived fee is ignored" do
    charge("Annual Fee", 95, Date.new(2026, 8, 1))
    charge("Annual Fee", 95, Date.new(2026, 8, 1)).update!(excluded: true)
    charge("Annual Fee Refund", -95, Date.new(2026, 8, 20))

    assert detect.refunded
  end

  test "a renewal at a lower fee replaces last year's higher one" do
    charge("Annual Fee", 550, Date.new(2025, 11, 17))
    charge("Annual Fee", 95, Date.new(2026, 11, 15))

    assert_equal [ 95, Date.new(2026, 11, 15) ], [ detect.amount, detect.date ]
  end

  test "a smaller fee later in the same year doesn't replace the main one" do
    charge("Renewal Membership Fee", 450, Date.new(2025, 11, 20))
    charge("Renewal Membership Fee", 175, Date.new(2026, 10, 20))

    assert_equal 450, detect.amount
  end

  test "pending charges are ignored" do
    charge("Annual Fee", 95, Date.new(2026, 11, 10), extra: { "plaid" => { "pending" => true } })

    assert_nil CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect
  end

  test "keeps a value saved after the card was loaded" do
    charge("Annual Fee", 250, Date.new(2026, 9, 8))
    stale = CreditCard.find(@card.id)
    @card.update!(annual_fee_month: 6)

    CreditCard::AnnualFeeDetector.new(stale, as_of: Date.new(2026, 11, 17)).apply!

    assert_equal [ 250, 6, 8 ], [ @card.reload.annual_fee, @card.annual_fee_month, @card.annual_fee_day ]
  end

  private
    def detect
      CreditCard::AnnualFeeDetector.new(@card, as_of: Date.new(2026, 11, 17)).detect
    end

    def charge(name, amount, date, extra: {})
      @account.entries.create!(name: name, amount: amount, currency: "USD", date: date, entryable: Transaction.new(extra: extra))
    end
end
