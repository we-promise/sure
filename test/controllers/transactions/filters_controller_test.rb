require "test_helper"

class Transactions::FiltersControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "renders the filter menu inside the lazy-loaded turbo frame" do
    get filters_transactions_url, headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "turbo-frame#transaction-filters" do
      assert_select "#transaction-filters-menu"
    end
  end

  test "preserves active filters as checked state" do
    account = @user.accessible_accounts.alphabetically.first

    get filters_transactions_url(q: { accounts: [ account.name ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "input[type=checkbox][name='q[accounts][]'][value='#{account.name}'][checked]"
  end

  test "groups the account filter by type, folded, with how many are checked" do
    get filters_transactions_url(q: { accounts: [ accounts(:depository).name ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    listed = css_select("details input[name='q[accounts][]']").map { |input| input["value"] }
    assert_equal @user.accessible_accounts.pluck(:name).sort, listed.sort
    assert_select "details[open]", count: 0
    assert_select "summary", text: /Cash\s+1 of 2/
    assert_select "summary", text: /Credit Cards\s+0 of 1/
    assert_select "input[type=checkbox][aria-label='Cash']:not([name])"
  end

  test "queues a missing exchange rate instead of making the menu wait for the provider" do
    accounts(:depository).update!(currency: "SEK")
    ExchangeRate.stubs(provider: mock("rate provider"), fallback_provider?: false)

    assert_enqueued_with(job: FetchExchangeRateJob, args: [ { from: "SEK", to: "USD", date: Date.current } ]) do
      get filters_transactions_url, headers: { "Turbo-Frame" => "transaction-filters" }
    end

    assert_response :success
    assert_select "details input[name='q[accounts][]'][value=?]", accounts(:depository).name
  end

  test "groups subcategories immediately after their parent in the category filter" do
    get filters_transactions_url, headers: { "Turbo-Frame" => "transaction-filters" }
    assert_response :success

    doc = Nokogiri::HTML::Document.parse(response.body)
    checkbox_values = doc.css("input[name='q[categories][]']").map { |node| node["value"] }

    parent_index = checkbox_values.index(categories(:food_and_drink).name)
    child_index = checkbox_values.index(categories(:subcategory).name)

    assert_not_nil parent_index
    assert_not_nil child_index
    assert_equal parent_index + 1, child_index
  end

  test "does not offer the balance updates filter, which only applies to an account's activity" do
    get filters_transactions_url, headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "#transaction-filters-menu button[data-id=?]", "balance_updates_filter", count: 0
  end

  test "offers the attachment filter in the filter menu" do
    get filters_transactions_url, headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "#transaction-filters-menu input[type=checkbox][name='q[attachment_status][]']", count: 2
  end

  test "preserves attachment and AI filter checked state" do
    get filters_transactions_url(q: { attachment_status: [ "with" ], ai_status: [ "history" ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "input[name='q[attachment_status][]'][value='with'][checked]"
    assert_select "input[name='q[attachment_status][]'][value='without'][checked]", count: 0
    assert_select "input[name='q[ai_status][]'][value='history'][checked]"
    assert_select "input[name='q[ai_status][]'][value='current'][checked]", count: 0
  end

  test "clear filters navigates the whole page outside the lazy frame" do
    get filters_transactions_url(q: { attachment_status: [ "with" ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "turbo-frame#transaction-filters" do
      assert_select "a[href=?][data-turbo-frame='_top']", transactions_path(clear_filters: true)
    end
  end

  test "preserves the reconciliation filter checked state and offers clear filters" do
    @user.family.update!(manual_reconciliation: true)

    get filters_transactions_url(q: { reconcile_status: [ "reconciled" ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "input[name='q[reconcile_status][]'][value='reconciled'][checked]"
    assert_select "input[name='q[reconcile_status][]'][value='unreconciled'][checked]", count: 0
    assert_select "input[name='q[reconcile_status][]'][value='cleared'][checked]", count: 0
    assert_select "turbo-frame#transaction-filters" do
      assert_select "a[href=?][data-turbo-frame='_top']", transactions_path(clear_filters: true)
    end
  end

  test "checks no reconciliation box for an unknown or absent status" do
    @user.family.update!(manual_reconciliation: true)

    [ { reconcile_status: [ "bogus" ] }, {} ].each do |q|
      get filters_transactions_url(q: q), headers: { "Turbo-Frame" => "transaction-filters" }

      assert_response :success
      assert_select "input[name='q[reconcile_status][]']", count: Entry.reconciled_statuses.size
      assert_select "input[name='q[reconcile_status][]'][checked]", count: 0
    end
  end

  test "omits the reconciliation filter when manual reconciliation is off" do
    @user.family.update!(manual_reconciliation: false)

    get filters_transactions_url(q: { reconcile_status: [ "reconciled" ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "input[name='q[reconcile_status][]']", count: 0
  end

  test "filter menu loads the merchant list on demand and keeps selected merchants in the form" do
    get filters_transactions_url(q: { merchants: [ "Amazon" ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "turbo-frame#transaction-filters turbo-frame#merchant_filter_options[loading=lazy][data-action=?]", "turbo:frame-load->list-filter#filter" do
      assert_select "input[type=hidden][name='q[merchants][]'][value=?]", "Amazon"
    end
    assert_select "input[type=checkbox][name='q[merchants][]']", count: 0
  end

  test "carries every account_ids filter through the menu as hidden fields" do
    depository = accounts(:depository)
    credit_card = accounts(:credit_card)

    get filters_transactions_url(q: { account_ids: [ depository.id, credit_card.id ] }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    values = css_select("turbo-frame#transaction-filters input[type=hidden][name='q[account_ids][]']").map { |input| input["value"] }
    assert_equal [ depository.id, credit_card.id ], values
  end

  test "carries an active_accounts_only filter through the menu as a hidden field" do
    get filters_transactions_url(q: { active_accounts_only: "false" }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "turbo-frame#transaction-filters input[type=hidden][name='q[active_accounts_only]'][value='false']", count: 1
  end

  test "carries an active_accounts_only filter of true through the menu with its value" do
    get filters_transactions_url(q: { active_accounts_only: "true" }),
        headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "turbo-frame#transaction-filters input[type=hidden][name='q[active_accounts_only]'][value='true']", count: 1
  end

  test "adds no account_ids or active_accounts_only field when neither filter is set" do
    get filters_transactions_url, headers: { "Turbo-Frame" => "transaction-filters" }

    assert_response :success
    assert_select "input[name='q[account_ids][]']", count: 0
    assert_select "input[name='q[active_accounts_only]']", count: 0
  end

  test "requires authentication" do
    delete session_url(sessions(:one)) rescue nil
    reset!

    get filters_transactions_url
    assert_redirected_to new_session_url
  end
end
