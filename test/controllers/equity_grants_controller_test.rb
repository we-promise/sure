require "test_helper"

class EquityGrantsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
    @grant = @account.equity_grants.create!(ticker: "ACME", grant_identifier: "RS1", total_units: 100)
  end

  test "stock plan accounts and accounts with grants have a grants tab, and it loads on its own" do
    get account_url(@account, tab: "grants")
    assert_select "turbo-frame[loading=lazy][src='#{account_equity_grants_path(@account)}']"

    @account.investment.update!(subtype: "brokerage")
    get account_url(@account)
    assert_select "turbo-frame[src='#{account_equity_grants_path(@account)}']", count: 1

    @grant.destroy!
    get account_url(@account)
    assert_response :success
    assert_select "turbo-frame[src='#{account_equity_grants_path(@account)}']", count: 0
  end

  test "lists upcoming and past vests" do
    security = Security.create!(ticker: "ACME", name: "Acme Corp")
    security.prices.create!(date: Date.current, price: 100, currency: "USD")
    @grant.update_columns(security_id: security.id)
    @grant.vests.create!(vest_date: Date.current + 30, units: "10.25")
    @grant.vests.create!(vest_date: Date.current - 30, units: 12, units_withheld: 4, net_proceeds: 1500)

    get account_equity_grants_url(@account)

    assert_response :success
    assert_select "[aria-label='Upcoming vests'] tbody tr", count: 1, text: /10\.25.*\$1,025\.00/m
    assert_select "[aria-label='Past vests'] tbody tr", count: 1, text: /12.*4.*\$1,500\.00/m
  end

  test "invites a first grant when there is none" do
    @grant.destroy!

    get account_equity_grants_url(@account)

    assert_select "a[href='#{new_account_equity_grant_path(@account)}']", count: 1
    assert_select "table", count: 0
  end

  test "says so beside a grant whose vests add up to more than it" do
    get account_equity_grants_url(@account)
    assert_no_match "more than was granted", response.body

    @grant.vests.create!(vest_date: Date.current + 30, units: 101)

    get account_equity_grants_url(@account)
    assert_match "The vests add up to more than was granted", response.body
  end

  test "drawing the tab asks no provider for a price or an exchange rate" do
    security = Security.create!(ticker: "ACME", name: "Acme Corp")
    security.prices.create!(date: Date.current, price: 100, currency: "GBP")
    @grant.update_columns(security_id: security.id)
    @grant.vests.create!(vest_date: Date.current + 30, units: 10)
    ExchangeRate.where(from_currency: "GBP").delete_all
    ExchangeRate.expects(:provider).never
    Security.any_instance.expects(:price_data_provider).never

    assert_enqueued_with(job: FetchExchangeRateJob) { get account_equity_grants_url(@account) }

    assert_response :success
    assert_match "1 grant couldn't be valued", CGI.unescapeHTML(response.body)
  end

  test "adds a grant" do
    get new_account_equity_grant_url(@account)
    assert_response :success

    post account_equity_grants_url(@account), params: { equity_grant: { ticker: "wxyz", grant_identifier: "RS2", grant_date: "2025-03-01", total_units: "240", grant_type: "option", strike_price: "12.5" } }

    grant = @account.equity_grants.find_by!(grant_identifier: "RS2")
    assert_equal [ "WXYZ", "option", 240, 12.5, Date.new(2025, 3, 1) ], [ grant.ticker, grant.grant_type, grant.total_units, grant.strike_price, grant.grant_date ]
    assert_redirected_to account_url(@account, tab: "grants")
  end

  test "a grant that can't be saved keeps the form open and says why" do
    assert_no_difference "EquityGrant.count" do
      post account_equity_grants_url(@account), params: { equity_grant: { ticker: "WXYZ", grant_identifier: "RS1" } }
    end

    assert_response :unprocessable_entity
    assert_select "input[name='equity_grant[ticker]'][value='WXYZ']"
    assert_match "has already been taken", response.body
  end

  test "edits a grant" do
    get edit_equity_grant_url(@grant)
    assert_response :success

    patch equity_grant_url(@grant), params: { equity_grant: { total_units: "120", notes: "Refresher" } }

    assert_equal [ 120, "Refresher", "RS1" ], [ @grant.reload.total_units, @grant.notes, @grant.grant_identifier ]

    patch equity_grant_url(@grant), params: { equity_grant: { total_units: "-1" } }
    assert_response :unprocessable_entity
    assert_equal 120, @grant.reload.total_units
  end

  test "forfeits a grant's remaining units, and editing can undo it" do
    @grant.vests.create!(vest_date: Date.current + 30, units: 10)

    post forfeit_equity_grant_url(@grant)
    assert_equal Date.current, @grant.reload.forfeited_on
    get account_equity_grants_url(@account)
    assert_select "[aria-label='Upcoming vests']", count: 0

    patch equity_grant_url(@grant), params: { equity_grant: { forfeited_on: "" } }
    assert_nil @grant.reload.forfeited_on
    get account_equity_grants_url(@account)
    assert_select "[aria-label='Upcoming vests']", count: 1
  end

  test "a date that doesn't exist is refused, and doesn't clear the one saved" do
    dates = { grant_date: Date.new(2025, 3, 1), forfeited_on: Date.new(2026, 1, 31) }
    @grant.update!(dates)

    dates.each do |name, date|
      [ "2026-02-30", "someday" ].each do |value|
        patch equity_grant_url(@grant), params: { equity_grant: { name => value, "#{name}_was" => date.iso8601 } }

        assert_response :unprocessable_entity, "#{name} #{value}"
        assert_equal date, @grant.reload.public_send(name), "#{name} #{value}"
      end

      patch equity_grant_url(@grant), params: { equity_grant: { name => "", "#{name}_was" => date.iso8601 } }
      assert_nil @grant.reload.public_send(name)
    end

    assert_no_difference "EquityGrant.count" do
      post account_equity_grants_url(@account), params: { equity_grant: { ticker: "WXYZ", grant_date: "2026-02-30" } }
    end
    assert_response :unprocessable_entity
  end

  test "saving a form opened before the grant was forfeited keeps it forfeited" do
    get edit_equity_grant_url(@grant)
    opened_with = css_select("input[type=hidden][name='equity_grant[forfeited_on_was]']").sole["value"].to_s
    @grant.forfeit!

    patch equity_grant_url(@grant), params: { equity_grant: { notes: "Refresher", forfeited_on: "", forfeited_on_was: opened_with } }
    assert_equal [ "Refresher", Date.current ], [ @grant.reload.notes, @grant.forfeited_on ]

    get edit_equity_grant_url(@grant)
    opened_with = css_select("input[type=hidden][name='equity_grant[forfeited_on_was]']").sole["value"]
    patch equity_grant_url(@grant), params: { equity_grant: { forfeited_on: "", forfeited_on_was: opened_with } }
    assert_nil @grant.reload.forfeited_on
  end

  test "saving a form opened before a correction changes only what was edited in it" do
    @grant.update!(strike_price: 5, grant_date: Date.new(2025, 3, 1), notes: "Old")
    get edit_equity_grant_url(@grant)
    form = css_select("[name^='equity_grant[']").to_h do |field|
      [ field["name"][/\[(.+)\]/, 1], field.name == "select" ? field.css("option[selected]").sole["value"] : field["value"].to_s ]
    end
    @grant.update!(ticker: "WXYZ", grant_identifier: "RS9", grant_type: "option", grant_date: Date.new(2025, 4, 1), total_units: 50, strike_price: 6)

    patch equity_grant_url(@grant), params: { equity_grant: form.merge("notes" => "New") }

    assert_equal [ "New", "WXYZ", "RS9", "option", Date.new(2025, 4, 1), 50, 6 ],
                 @grant.reload.then { |grant| [ grant.notes, grant.ticker, grant.grant_identifier, grant.grant_type, grant.grant_date, grant.total_units, grant.strike_price ] }
  end

  test "notes of several lines are edited in a field that keeps the lines" do
    @grant.update!(notes: "One\nTwo")

    get edit_equity_grant_url(@grant)

    assert_equal "One\nTwo", css_select("textarea[name='equity_grant[notes]']").sole.text.delete_prefix("\n")
    patch equity_grant_url(@grant), params: { equity_grant: { total_units: "120", notes: "One\r\nTwo", notes_was: "One\r\nTwo" } }
    assert_equal [ 120, "One\nTwo" ], [ @grant.reload.total_units, @grant.notes ]
  end

  test "the button that deletes a vest names its grant" do
    other = @account.equity_grants.create!(ticker: "WXYZ")
    [ @grant, other ].each { |grant| grant.vests.create!(vest_date: Date.new(2020, 3, 15), units: 1) }

    get account_equity_grants_url(@account)

    [ "ACME · RS1", "WXYZ" ].each do |name|
      assert_select "[aria-label='Delete the March 15, 2020 vest of #{name}']", count: 1
      # The question it asks names it too.
      assert_operator response.body.scan("March 15, 2020 vest of #{name}").size, :>, 1
    end
  end

  test "the button that deletes a grant says its vests go too" do
    get account_equity_grants_url(@account)

    assert_includes response.body, "All its vests are deleted with it"
  end

  test "an account whose subtype was changed can still add to its grants" do
    @account.investment.update!(subtype: "brokerage")

    get account_equity_grants_url(@account)
    assert_select "a[href='#{new_account_equity_grant_path(@account)}']"
    assert_difference("@account.equity_grants.count", 1) { post account_equity_grants_url(@account), params: { equity_grant: { ticker: "WXYZ" } } }
  end

  test "an update without the grant's fields is a bad request" do
    grant = @account.equity_grants.create!(ticker: "ACME")

    patch equity_grant_path(grant)

    assert_response :bad_request
  end

  test "deletes a grant with its vests" do
    @grant.vests.create!(vest_date: Date.current, units: 1)

    assert_difference [ "EquityGrant.count", "EquityVest.count" ], -1 do
      delete equity_grant_url(@grant)
    end
  end

  test "someone the account is shared with to view sees the grants and can't change them" do
    share_with_member("read_only")

    get account_equity_grants_url(@account)
    assert_select "[data-testid='grants-tab']", text: /RS1/
    assert_select "[data-testid='grants-tab'] a, [data-testid='grants-tab'] button", count: 0

    assert_no_changes -> { [ EquityGrant.count, @grant.reload.attributes ] } do
      get new_account_equity_grant_url(@account)
      assert_response :redirect
      post account_equity_grants_url(@account), params: { equity_grant: { ticker: "WXYZ" } }
      patch equity_grant_url(@grant), params: { equity_grant: { total_units: "5" } }
      post forfeit_equity_grant_url(@grant)
      delete equity_grant_url(@grant)
    end
  end

  test "someone the account isn't shared with can't reach its grants" do
    @account.account_shares.destroy_all
    sign_in users(:family_member)

    get account_equity_grants_url(@account)
    assert_response :not_found
    patch equity_grant_url(@grant), params: { equity_grant: { total_units: "5" } }
    assert_response :not_found
  end

  private
    def share_with_member(permission)
      member = users(:family_member)
      @account.account_shares.find_or_initialize_by(user: member).update!(permission: permission)
      sign_in member
    end
end
