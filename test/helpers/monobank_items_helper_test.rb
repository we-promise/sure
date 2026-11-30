require "test_helper"

class MonobankItemsHelperTest < ActionView::TestCase
  test "budget only, without the hint" do
    text = monobank_skipped_accounts_tooltip({ "budget" => 2 }, show_budget_hint: false)

    assert_includes text, "one statement request per minute"
    assert_not_includes text, "MONOBANK_MAX_STATEMENT_REQUESTS_PER_SYNC"
  end

  test "budget with the hint names the env var" do
    assert_includes monobank_skipped_accounts_tooltip({ "budget" => 1 }, show_budget_hint: true),
                    "MONOBANK_MAX_STATEMENT_REQUESTS_PER_SYNC"
  end

  test "rate limit alone never shows the env hint" do
    text = monobank_skipped_accounts_tooltip({ "rate_limited" => 1 }, show_budget_hint: true)

    assert_includes text, "Monobank throttled a request"
    assert_not_includes text, "MONOBANK_MAX_STATEMENT_REQUESTS_PER_SYNC"
  end

  test "both reasons" do
    text = monobank_skipped_accounts_tooltip({ "budget" => 1, "rate_limited" => 1 }, show_budget_hint: true)

    assert_includes text, "one statement request per minute"
    assert_includes text, "Monobank throttled a request"
    assert_includes text, "MONOBANK_MAX_STATEMENT_REQUESTS_PER_SYNC"
  end
end
