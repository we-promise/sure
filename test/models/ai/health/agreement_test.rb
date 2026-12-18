require "test_helper"

class Ai::Health::AgreementTest < ActiveSupport::TestCase
  setup { Ai::Comparison.delete_all }

  test "agreement is counted per model pair and confidence band, the comparison model's confidence first" do
    compare(0.95, agreed: true)
    compare(0.92, agreed: false)
    compare(0.6, agreed: true)
    compare(nil, primary_confidence: 0.7, agreed: true)
    compare(nil, agreed: false)
    compare(0.95, agreed: true, created_at: 31.days.ago)

    assert_equal [ [ nil, 1, 0 ], [ 0.5, 1, 100 ], [ 0.7, 1, 100 ], [ 0.9, 2, 50 ] ], rows.map { [ _1.band, _1.count, _1.percent ] }
    assert_equal [ 0.7, 0.9, nil ], rows.drop(1).map(&:ceiling)
    assert_equal [ "gpu/qwen3-8b", "jev/jev-latest" ], [ rows.first.primary, rows.first.shadow ]
  end

  private
    def rows = Ai::Health::Agreement.rows

    def compare(confidence, agreed:, **attributes)
      Ai::Comparison.create!(family: families(:dylan_family), feature: "categorize", agreed:, shadow_confidence: confidence,
                             primary_route: { endpoint: "gpu", model: "qwen3-8b" }, shadow_route: { endpoint: "jev", model: "jev-latest" }, **attributes)
    end
end
