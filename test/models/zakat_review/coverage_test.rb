require "test_helper"

class ZakatReview::CoverageTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @date = Date.new(2024, 6, 1)
    @old = Date.new(2023, 5, 1)
    @answers = { "gold_price" => "100", "silver_price" => "1", "quote_source" => "Dated dealer quote",
      "confirmed" => "1", "accounts" => {} }
  end

  test "assesses resale property vehicles and inventory from dated market value" do
    [ Property, Vehicle, OtherAsset ].each do |type|
      asset = account(type, value: 100_000, opening: @old)
      @answers["accounts"] = { asset.id => trade_facts }
      assessment = report

      assert_empty assessment.issues, type.name
      assert_equal :mature, assessment.rows.first[:classification]
      assert_equal @old, assessment.rows.first[:start_on]
      assert_equal 2500, assessment.calculation.total
    end
  end

  test "distinguishes recent purchases and verified carried capital" do
    asset = account(Property, value: 100_000, opening: @date - 10)
    @answers["accounts"][asset.id] = trade_facts
    assert_equal :pending, report.rows.first[:classification]
    assert_equal 0, report.calculation.total

    @answers["accounts"][asset.id].merge!("capital_origin" => "carried", "capital_on" => @old.iso8601,
      "capital_evidence" => "Continued business holdings", "capital_confirmed" => "1")
    assessment = report
    assert_equal :mature, assessment.rows.first[:classification]
    assert_equal 2500, assessment.calculation.total

    @answers["accounts"][asset.id].delete("capital_evidence")
    assessment = report
    refute assessment.complete?
    assert_includes assessment.issues, [ :asset_capital, asset.name ]
  end

  test "exempts personal and operating assets without deducting genuine liabilities" do
    raw = { Property => "rental", Vehicle => "operational", OtherAsset => "personal", Loan => "debt" }
    raw.each do |type, kind|
      asset = account(type, value: 80_000, opening: @old)
      @answers["accounts"][asset.id] = { "kind" => kind, "share" => "100" }
    end
    @answers["metal_lots"] = [ metal("gold", weight: "100", purity: "24", purpose: "savings") ]
    assessment = report
    assert_empty assessment.issues
    assert_equal [ :debt, :exempt, :exempt, :exempt ], assessment.rows.pluck(:classification).sort
    assert_equal 250, assessment.calculation.total
  end

  test "calculates fine weight and Hawl separately for gold silver and personal jewelry" do
    @answers["metal_lots"] = [
      metal("gold", weight: "120", purity: "18", disposals: "#{@date - 10},4"),
      metal("gold", weight: "12", purity: "24", acquired_on: @date - 10),
      metal("silver", weight: "700", purity: "90", disposals: "#{@date - 10},10"),
      metal("silver", weight: "100", purity: "99", acquired_on: @date - 10),
      metal("gold", weight: "40", purity: "22", purpose: "jewelry")
    ]
    assessment = report
    assert_empty assessment.issues
    assert_equal [ 87, 12, 621, 99 ], assessment.metal_lots.rows.pluck(:weight).first(4)
    assert_in_delta 36.6667, assessment.metal_lots.rows.last[:weight], 0.0001
    assert_equal %i[mature pending mature pending exempt], assessment.metal_lots.rows.pluck(:status)
    assert_equal BigDecimal("233.025"), assessment.calculation.total
  end

  test "leaves invalid or specialized assets unresolved without erasing a verified subtotal" do
    crypto = account(Crypto, value: 60_000, opening: @old)
    @answers["accounts"][crypto.id] = { "kind" => "specialized", "share" => "100" }
    @answers["metal_lots"] = [ metal("gold", weight: "100", purity: "24") ]
    assessment = report
    refute assessment.complete?
    assert assessment.verified_subtotal?
    assert_equal :religious_review, assessment.rows.first[:classification]
    assert_equal 250, assessment.calculation.total

    @answers["metal_lots"].first["disposals"] = "#{@date},101"
    assessment = report
    assert_includes assessment.issues, [ :metal_evidence, nil ]
    assert_not assessment.verified_subtotal?
  end

  test "assesses callable trade receivables and flags uncollectible rights" do
    asset = account(OtherAsset, value: 20_000, opening: @old)
    facts = trade_facts.merge("kind" => "receivable", "collectible" => "1", "acquisition_method" => "trade_receivable",
      "capital_origin" => "carried", "capital_on" => @old.iso8601, "capital_evidence" => "Trade invoice",
      "capital_confirmed" => "1")
    @answers["accounts"][asset.id] = facts
    assert_equal 500, report.calculation.total
    facts.delete("collectible")
    assert_includes report.issues, [ :asset_receivable, asset.name ]
  end

  test "follows evidenced trade principal through a sale and reinvestment" do
    sold = account(Property, value: 0, opening: @old)
    sold.entries.valuations.first.update!(amount: 12_000)
    replacement = account(Vehicle, value: 15_000, opening: @date - 5)
    replacement.entries.valuations.first.update!(amount: 8_000)
    wallet = @user.family.accounts.create!(name: "Trade cash", owner: @user, currency: "USD", balance: 7000,
      accountable: Depository.new, status: "active")
    wallet.entries.create!(entryable: Valuation.new(kind: "opening_anchor"), date: @old, name: "Opening cash", currency: "USD", amount: 0)
    # Older unchanged savings independently maintain the cash Nisab.
    wallet.entries.create!(entryable: Transaction.new, date: @old + 1, name: "Savings", currency: "USD", amount: -9000)
    sale = wallet.entries.create!(entryable: Transaction.new, date: @date - 10, name: "Sale", currency: "USD", amount: -15_000)
    funding = wallet.entries.create!(entryable: Transaction.new, date: @date - 5, name: "Replacement", currency: "USD", amount: 8000)
    wallet.balances.create!(date: @date, currency: "USD", balance: 16_000, start_cash_balance: 16_000)
    @answers.merge!("historical_ceiling" => "100", "historical_source" => "Dealer records",
      "historical_start" => @old.iso8601, "historical_end" => @date.iso8601)
    @answers["accounts"] = {
      sold.id => trade_facts.merge("kind" => "disposed", "sale_entry" => sale.id),
      replacement.id => trade_facts.merge("capital_origin" => "carried", "capital_confirmed" => "1", "funding_entry" => funding.id),
      wallet.id => { "kind" => "cash", "share" => "100", "spending_sources" => "#{funding.id},#{sale.id},8000" }
    }

    assessment = report
    assert_empty assessment.issues
    assert_equal @old, assessment.rows.find { |row| row[:id] == replacement.id }[:start_on]
    assert_equal [ 16_000, 13_000 ], assessment.calculation.amounts.fetch("cash")
    assert_equal [ 15_000, 15_000 ], assessment.calculation.amounts.fetch("trade")
    assert_equal 700, assessment.calculation.total
  end

  test "uses confirmed liability repayments as expenses and classifies interest separately" do
    debt = account(Loan, value: 50_000, opening: @old)
    wallet = @user.family.accounts.create!(name: "Savings", owner: @user, currency: "USD", balance: 12_000,
      accountable: Depository.new, status: "active")
    wallet.entries.create!(entryable: Valuation.new(kind: "opening_anchor"), date: @old, name: "Opening cash", currency: "USD", amount: 0)
    wallet.entries.create!(entryable: Transaction.new, date: @old + 1, name: "Savings", currency: "USD", amount: -12_000)
    debit = wallet.entries.create!(entryable: Transaction.new, date: @date - 10, name: "Payment", currency: "USD", amount: 1000)
    credit = debt.entries.create!(entryable: Transaction.new, date: debit.date, name: "Loan payment", currency: "USD", amount: -1000)
    Transfer.create!(outflow_transaction: debit.entryable, inflow_transaction: credit.entryable, status: "confirmed")
    interest = wallet.entries.create!(entryable: Transaction.new, date: @date - 5, name: "Bank interest", currency: "USD", amount: -1000)
    wallet.balances.create!(date: @date, currency: "USD", balance: 12_000, start_cash_balance: 12_000)
    @answers.merge!("historical_ceiling" => "100", "historical_source" => "Dealer records",
      "historical_start" => @old.iso8601, "historical_end" => @date.iso8601)
    @answers["accounts"][wallet.id] = { "kind" => "cash", "share" => "100" }
    @answers["accounts"][debt.id] = { "kind" => "debt" }
    assert_includes report.issues, [ :hawl_income, nil ]
    @answers["accounts"][wallet.id]["income_treatments"] = "#{interest.id},excluded"
    assessment = report
    assert_empty assessment.issues
    assert_equal [ 11_000, 11_000 ], assessment.calculation.amounts.fetch("cash")
    assert_equal 275, assessment.calculation.total
  end

  test "separates eligible trading positions from brokerage cash" do
    brokerage = account(Investment, value: 22_000, opening: @old)
    brokerage.balances.find_by!(date: @date).update!(start_cash_balance: 10_000, start_non_cash_balance: 12_000)
    brokerage.balances.create!(date: @old, currency: "USD", balance: 20_000, start_cash_balance: 20_000)
    security = securities(:aapl)
    trade = Trade.new(security: security, qty: 10, price: 1000, currency: "USD")
    brokerage.entries.create!(entryable: trade, date: @old + 1, name: "Purchase", currency: "USD", amount: 10_000)
    brokerage.holdings.create!(date: @date, security: security, qty: 10, price: 1200, amount: 12_000, currency: "USD")
    @answers.merge!("historical_ceiling" => "100", "historical_source" => "Dealer records",
      "historical_start" => @old.iso8601, "historical_end" => @date.iso8601)
    @answers["accounts"][brokerage.id] = trade_facts.merge("kind" => "cash", "cash_available" => "1",
      "holdings_treatment" => "trade", "opening_lots" => "#{@old},20000")

    assessment = report
    assert_empty assessment.issues
    assert_equal [ 10_000, 10_000 ], assessment.calculation.amounts.fetch("cash")
    assert_equal [ 12_000, 12_000 ], assessment.calculation.amounts.fetch("trade")
    assert_equal 550, assessment.calculation.total

    @answers["accounts"][brokerage.id]["holdings_treatment"] = "restricted"
    assessment = report
    refute assessment.complete?
    assert assessment.verified_subtotal?
    assert_equal 250, assessment.calculation.total
  end

  private
    def report
      review = ZakatReview.new(user: @user, assessment_date: @date, currency: "USD",
        method_version: ZakatReview::METHOD, answers: @answers)
      ZakatReview::Report.new(review, @user)
    end

    def account(type, value:, opening:)
      asset = @user.family.accounts.create!(name: "Zakat #{type.name}", owner: @user, currency: "USD", balance: value,
        accountable: type.new, status: "active")
      asset.entries.create!(entryable: Valuation.new(kind: "opening_anchor"), date: opening,
        name: "Original amount", currency: "USD", amount: value / 2)
      asset.balances.create!(date: @date, currency: "USD", balance: value, start_non_cash_balance: value)
      asset
    end

    def trade_facts
      { "kind" => "trade", "share" => "100", "acquisition_method" => "purchase", "capital_origin" => "new",
        "trade_intent" => "1", "value_confirmed" => "1" }
    end

    def metal(name, weight:, purity:, purpose: "savings", acquired_on: @old, disposals: nil)
      { "metal" => name, "weight" => weight, "purity" => purity, "purity_unit" => name == "gold" ? "karat" : "percent",
        "unit" => "g", "acquired_on" => acquired_on.iso8601, "acquisition_method" => "purchase",
        "purpose" => purpose, "disposals" => disposals }
    end
end
