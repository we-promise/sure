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

  test "a total that didn't add up is described plainly when its amounts weren't all stored" do
    purchase = purchases(:allegro_awaiting)

    [ { "items" => "10.00" }, { "items" => "10.00", "shipping" => "x", "discount" => "0", "expected" => "10", "actual" => "12" } ].each do |amounts|
      assert_equal I18n.t("purchases.review_reasons.items_mismatch"),
                   purchase_review_reason(purchase, { "reason" => "items_mismatch" }.merge(amounts))
    end
  end

  test "a tag route reads as the mailbox's plus address, after a + already in the mailbox name" do
    tag = PurchaseInboxRoute.new(kind: :tag, value: "bob-x1")
    sender = PurchaseInboxRoute.new(kind: :sender, value: "bob@example.com")

    assert_equal "orders+bob-x1@shop.example", purchase_inbox_route_address(tag, OpenStruct.new(username: "Orders@Shop.example"))
    assert_equal "orders+team+bob-x1@shop.example", purchase_inbox_route_address(tag, OpenStruct.new(username: "orders+team@shop.example"))
    assert_equal "bob-x1", purchase_inbox_route_address(tag, OpenStruct.new(username: "orders"))
    assert_equal "bob@example.com", purchase_inbox_route_address(sender, OpenStruct.new(username: "orders@shop.example"))
  end
end
