require "test_helper"

class Zakat::AssetClassifierTest < ActiveSupport::TestCase
  %w[hanafi shafii maliki hanbali].each do |madhhab|
    test "#{madhhab} includes owned ordinary cash and a confirmed current account" do
      result = classify([
        { id: "cash", kind: "cash", balance: "40000.00", ownership_fraction: "1" },
        { id: "bank", kind: "Depository", subtype: "checking", balance: "1200.00", ownership_fraction: "1" }
      ], madhhab: madhhab)

      assert_equal [ "cash", "bank" ], result[:included].pluck(:id)
      assert_equal [ BigDecimal("40000"), BigDecimal("1200") ], result[:included].pluck(:amount)
      assert_empty result[:unresolved]
    end
  end

  test "attributes the confirmed share of shared cash once" do
    result = classify([
      { id: "share", kind: "cash", balance: "1000", ownership_fraction: "0.25" },
      { id: "attributed", kind: "cash", balance: "1000", ownership_fraction: "0.25", attributed_balance: "250" },
      { id: "attributed_only", kind: "cash", attributed_balance: "125" }
    ])

    assert_equal [ BigDecimal("250"), BigDecimal("250"), BigDecimal("125") ], result[:included].pluck(:amount)
    assert_empty result[:missing_data]
  end

  test "keeps visible cash with an unknown or invalid financial share unresolved" do
    result = classify([
      { id: "shared", kind: "cash", balance: "1000", permission: "full_control" },
      { id: "invalid", kind: "cash", balance: "1000", ownership_fraction: "1.25" }
    ])

    assert_equal [ "shared", "invalid" ], result[:unresolved].pluck(:id)
    assert_nil result[:unresolved].first[:amount]
    assert_includes result[:missing_data], "Provide an ownership fraction or attributed balance for asset shared"
    assert_empty result[:included]
  end

  test "uses snapshot conversions in the assessment currency and preserves zero" do
    result = classify([
      { id: "converted", kind: "cash", currency: "USD", balance: "200", converted_balance: "180", ownership_fraction: "0.5" },
      { id: "foreign_attributed", kind: "cash", currency: "USD", attributed_balance: "0", ownership_fraction: "0.5" },
      { id: "missing_fx", kind: "cash", currency: "USD", balance: "200", ownership_fraction: "1" },
      { id: "zero", kind: "cash", balance: "0", ownership_fraction: "1" }
    ])

    assert_equal [ "converted", "foreign_attributed", "zero" ], result[:included].pluck(:id)
    assert_equal [ BigDecimal("90"), BigDecimal("0"), BigDecimal("0") ], result[:included].pluck(:amount)
    assert_equal [ "missing_fx" ], result[:unresolved].pluck(:id)
    assert_nil result[:unresolved].first[:amount]
    assert_equal [ "Provide a converted balance for asset missing_fx" ], result[:missing_data]
  end

  test "keeps missing, negative and nonfinite cash balances unresolved" do
    assets = [ nil, "-50.00", "NaN" ].map.with_index do |balance, id|
      { id: id, kind: "cash", balance: balance, ownership_fraction: "1" }
    end

    result = classify(assets)

    assert_equal [ 0, 1, 2 ], result[:unresolved].pluck(:id)
    assert_equal [ nil, nil, nil ], result[:unresolved].pluck(:amount)
    assert_equal 3, result[:missing_data].size
  end

  test "reports unknown purpose and leaves unverified asset rules unresolved" do
    result = classify([
      { id: "property", kind: "property", subtype: "investment_property", balance: "100000" },
      { id: "home", kind: "property", purpose: "primary_residence", balance: "200000" },
      { id: "gold", kind: "investment", subtype: "gold", balance: "5000" },
      { id: "savings", kind: "depository", subtype: "savings", balance: "5000" },
      { id: "unknown" }
    ])

    assert_empty result[:included]
    assert_empty result[:excluded]
    assert_equal [ "property", "home", "gold", "savings", "unknown" ], result[:unresolved].pluck(:id)
    assert_includes result[:missing_data], "Confirm acquisition purpose for asset property"
    assert_includes result[:missing_data], "Confirm the bank product for asset savings"
    assert_includes result[:missing_data], "Confirm asset kind for asset unknown"
  end

  test "requires a supported school and an assessment currency" do
    assets = [ { id: "cash", kind: "cash", balance: "1", ownership_fraction: "1" } ]

    [ nil, "unknown" ].each do |madhhab|
      assert_equal [ "Provide a supported madhhab for asset cash" ], classify(assets, madhhab: madhhab)[:missing_data]
    end
    assert_equal [ "Provide an assessment currency for asset cash" ], classify(assets, currency: nil)[:missing_data]
  end

  private
    def classify(assets, madhhab: "maliki", currency: "EUR")
      Zakat::AssetClassifier.new(assets: assets, currency: currency, madhhab: madhhab).call
    end
end
