require "test_helper"

class EquityGrantImportsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
  end

  test "imports vests from an uploaded file" do
    get new_account_equity_grant_import_url(@account)
    assert_response :success

    upload "grant_id,vest_date,units\nRS1,2026-03-15,60\n", ticker: "acme"

    grant = @account.equity_grants.sole
    assert_equal [ "RS1", "ACME" ], [ grant.grant_identifier, grant.ticker ]
    assert_equal [ [ Date.new(2026, 3, 15), 60 ] ], grant.vests.pluck(:vest_date, :units)
    assert_redirected_to account_url(@account, tab: "grants")
    assert_equal "1 vest imported.", flash[:notice]
  end

  test "names the first rows that had a problem and counts the rest" do
    upload "grant_id,vest_date,units\nRS1,2026-03-15,60\n" + "RS1,never,60\n" * 5, ticker: "ACME"

    assert_equal 1, EquityVest.count
    assert_match(/\A1 vest imported\. Row 3: .* Row 5: .* 2 more rows had problems\.\z/, flash[:alert])
  end

  test "rows with very many values for one thing don't make the notice too long to send" do
    header = "grant_id,vest_date#{",units" * 1000}\n"
    conflicting = Array.new(3) { |index| "RS1,2026-0#{index + 4}-15,#{(1..1000).to_a.join(",")}\n" }

    upload header + "RS1,2026-03-15,60\n" + conflicting.join, ticker: "ACME"

    assert_redirected_to account_url(@account, tab: "grants")
    assert_match(/\A1 vest imported\. Row 3: .*"1" and "2"/, flash[:alert])
    assert_equal 1, EquityVest.count
  end

  test "a file that can't be read keeps the form open and says why" do
    upload "a;b\n1;2\n", ticker: "ACME"
    assert_response :unprocessable_entity
    assert_match "needs at least the columns grant_id, vest_date and units", response.body
    assert_select "input[name=ticker][value=ACME]"

    post account_equity_grant_imports_url(@account)
    assert_response :unprocessable_entity
    assert_match "Choose a CSV file", response.body
  end

  test "the template imports as it is" do
    get template_account_equity_grant_imports_url(@account)
    assert_equal "text/csv", response.media_type

    upload response.body

    assert_equal "3 vests imported.", flash[:notice]
    assert_equal %w[option rsu], @account.equity_grants.pluck(:grant_type).sort
  end

  test "someone the account is shared with to view can't import" do
    @account.account_shares.find_or_initialize_by(user: users(:family_member)).update!(permission: "read_only")
    sign_in users(:family_member)

    assert_no_difference("EquityGrant.count") { upload "grant_id,vest_date,units\nRS1,2026-03-15,60\n", ticker: "ACME" }
  end

  private
    def upload(content, **params)
      file = uploaded_file(filename: "vests.csv", content_type: "text/csv", content: content)
      post account_equity_grant_imports_url(@account), params: { file: file, **params }
    end
end
