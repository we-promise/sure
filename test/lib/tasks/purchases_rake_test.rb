require "test_helper"

RakeTaskTestHelper.load_task("purchases:revalidate", "purchases")
RakeTaskTestHelper.load_task("purchases:backfill_domains", "purchases")

class PurchasesRakeTest < ActiveSupport::TestCase
  include EntriesTestHelper

  test "revalidate clears an items mismatch the current rules accept, without calling the AI" do
    purchase = linked_fixture_purchase
    raw = build_purchase_extraction(
      total: BigDecimal("73.58"), shipping_cost: BigDecimal("0"), discount_total: BigDecimal("10.95"),
      items: [ { "name" => "Filter", "amount" => "43.68" }, { "name" => "Bags", "amount" => "29.90" } ]
    ).to_h.as_json
    purchase.update!(ai_metadata: { "raw_output" => raw, "validation" => [ { "reason" => "items_mismatch" } ] },
                     review_reasons: [ { "reason" => "items_mismatch", "expected" => "62.63", "actual" => "73.58" } ])
    still_wrong = purchases(:allegro_awaiting)
    still_wrong.update!(ai_metadata: { "raw_output" => raw.merge("total" => "99.00") },
                        review_reasons: [ { "reason" => "items_mismatch" } ])
    RakeTaskTestHelper.prepare("purchases:revalidate")
    Provider::Registry.expects(:preferred_llm_provider).never

    out, = capture_io { Rake::Task["purchases:revalidate"].invoke }

    assert_match "cleared=1", out
    assert_empty purchase.reload.review_reasons
    assert_empty purchase.ai_metadata["validation"]
    assert_equal [ "items_mismatch" ], still_wrong.reload.review_reasons.map { _1["reason"] }
  end

  test "backfill_domains reads the shop's domain from stored emails and skips receipts" do
    email = create_email_purchase
    email.update!(status: :awaiting_payment)
    receipt = attach_receipt(create_transaction(account: accounts(:depository), amount: 50, name: "Corner Grocer")).purchase
    RakeTaskTestHelper.prepare("purchases:backfill_domains")
    Provider::Registry.expects(:preferred_llm_provider).never

    out, = capture_io { Rake::Task["purchases:backfill_domains"].invoke }

    assert_match "updated=1", out
    assert_equal "amazon.com", email.reload.merchant_domain
    assert_nil receipt.reload.merchant_domain
  end
end
