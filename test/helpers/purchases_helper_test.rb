require "test_helper"

class PurchasesHelperTest < ActionView::TestCase
  test "a month group's title names the month on its own, not as part of a date" do
    month = Date.new(2026, 11, 1)

    assert_equal "November 2026", purchase_month_title(month)
    I18n.with_locale(:pl) { assert_equal "Listopad 2026", purchase_month_title(month) }
  end

  test "a scanned receipt's review reasons are worded on the purchase page in every language" do
    purchase = purchases(:allegro_awaiting)
    reasons = %w[ai_unavailable currency_mismatch duplicate_receipt invalid_nip items_total_mismatch old_date
                 possible_duplicates split_after_booking vat_total_mismatch]

    %i[en pl].each do |locale|
      I18n.with_locale(locale) do
        reasons.each do |key|
          assert I18n.exists?("purchases.review_reasons.#{key}", locale), "#{locale}: #{key} missing"
          assert_equal I18n.t("purchases.review_reasons.#{key}"), purchase_review_reason(purchase, { "reason" => key })
        end
      end
    end
  end
end
