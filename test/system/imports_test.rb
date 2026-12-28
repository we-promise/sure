require "application_system_test_case"

class ImportsTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)

    # Trade securities will be imported as "offline" tickers, and the security
    # mapping step offers a plain ticker field instead of a provider search.
    Security.stubs(:provider).returns(nil)
    Security.stubs(:providers).returns([])
  end

  test "transaction import" do
    visit new_import_path

    click_on "Raw Data"
    click_on "Import transactions"

    within_testid("import-tabs") do
      click_on "Copy & Paste"
    end

    fill_in "import[raw_file_str]", with: file_fixture("imports/transactions.csv").read

    find_field("import[raw_file_str]").find(:xpath, "./ancestor::form").click_button("Upload CSV")

    select "Date", from: "import[date_col_label]"
    select "YYYY-MM-DD", from: "import[date_format]"
    select "Amount", from: "import[amount_col_label]"
    select "Account", from: "import[account_col_label]"
    select "Name", from: "import[name_col_label]"
    select "Category", from: "import[category_col_label]"
    select "Tags", from: "import[tags_col_label]"
    select "Notes", from: "import[notes_col_label]"

    click_on "Apply configuration"

    click_on "Next step"

    assert_selector "h1", text: "Assign your categories"
    click_on "Next"

    assert_selector "h1", text: "Assign your tags"
    click_on "Next"

    assert_selector "h1", text: "Assign your accounts"
    click_on "Next"

    click_on "Publish import"

    assert_text "Import in progress"

    perform_enqueued_jobs

    click_on "Check status"

    assert_text "Import successful"

    click_on "Back to dashboard"
  end

  test "trade import" do
    visit new_import_path

    click_on "Raw Data"
    click_on "Import investments"

    within_testid("import-tabs") do
      click_on "Copy & Paste"
    end

    fill_in "import[raw_file_str]", with: file_fixture("imports/trades.csv").read

    find_field("import[raw_file_str]").find(:xpath, "./ancestor::form").click_button("Upload CSV")

    select "date", from: "import[date_col_label]"
    select "YYYY-MM-DD", from: "import[date_format]"
    select "qty", from: "import[qty_col_label]"
    select "ticker", from: "import[ticker_col_label]"
    select "price", from: "import[price_col_label]"
    select "account", from: "import[account_col_label]"

    click_on "Apply configuration"

    click_on "Next step"

    assert_selector "h1", text: "Assign your accounts"
    click_on "Next"

    # AAPL and MSFT match fixture securities; every other ticker has to be mapped.
    assert_selector "h1", text: "Assign your securities"

    %w[AMZN GOOGL META].each do |ticker|
      form = find(:xpath, "//form[.//span[normalize-space()='#{ticker}']]")
      form.fill_in "import_mapping[value]", with: ticker
      form.find_field("import_mapping[value]").send_keys(:tab)
      assert_selector :xpath, "//form[.//span[normalize-space()='#{ticker}']]//input[@name='import_mapping[value]'][@value='#{ticker}']"
    end

    # A save that fails keeps the step, and can be retried.
    page.execute_script(<<~JS)
      document.addEventListener("turbo:before-fetch-request", (event) => {
        event.detail.url = new URL("http://127.0.0.1:1/");
      }, { once: true });
    JS
    find(:xpath, "//form[.//span[normalize-space()='NVDA']]").fill_in "import_mapping[value]", with: "NVDA"
    click_on "Next"
    assert_text "A change couldn't be saved"
    assert_selector "h1", text: "Assign your securities"
    page.execute_script("document.body.dataset.beforeRetry = ''")
    click_on "Try again"
    assert_no_selector "body[data-before-retry]"

    # The last one goes straight to the header's Confirm step, which waits for
    # the save.
    find(:xpath, "//form[.//span[normalize-space()='TSLA']]").fill_in "import_mapping[value]", with: "TSLA"
    within("header") { click_link "Confirm" }

    click_on "Publish import"

    assert_text "Import in progress"

    perform_enqueued_jobs

    click_on "Check status"

    assert_text "Import successful"

    click_on "Back to dashboard"
  end

  test "account import" do
    visit new_import_path

    click_on "Raw Data"
    click_on "Import accounts"

    within_testid("import-tabs") do
      click_on "Copy & Paste"
    end

    fill_in "import[raw_file_str]", with: file_fixture("imports/accounts.csv").read

    find_field("import[raw_file_str]").find(:xpath, "./ancestor::form").click_button("Upload CSV")

    select "type", from: "import[entity_type_col_label]"
    select "name", from: "import[name_col_label]"
    select "amount", from: "import[amount_col_label]"

    click_on "Apply configuration"

    click_on "Next step"

    assert_selector "h1", text: "Assign your account types"

    all("form").each do |form|
      within(form) do
        select = form.find("select")
        select "Depository", from: select["id"]
        sleep 0.5
      end
    end

    click_on "Next"

    click_on "Publish import"

    assert_text "Import in progress"

    perform_enqueued_jobs

    click_on "Check status"

    assert_text "Import successful"

    click_on "Back to dashboard"
  end

  test "mint import" do
    visit new_import_path

    # Pending CSV-style imports default the dialog to the Raw Data tab; Mint lives under Financial Tools.
    click_on "Financial Tools"
    click_on "Import from Mint"

    within_testid("import-tabs") do
      click_on "Copy & Paste"
    end

    fill_in "import[raw_file_str]", with: file_fixture("imports/mint.csv").read

    find_field("import[raw_file_str]").find(:xpath, "./ancestor::form").click_button("Upload CSV")

    click_on "Apply configuration"

    click_on "Next step"

    assert_selector "h1", text: "Assign your categories"
    click_on "Next"

    assert_selector "h1", text: "Assign your tags"
    click_on "Next"

    assert_selector "h1", text: "Assign your accounts"
    click_on "Next"

    click_on "Publish import"

    assert_text "Import in progress"

    perform_enqueued_jobs

    click_on "Check status"

    assert_text "Import successful"

    click_on "Back to dashboard"
  end

  test "actual import" do
    visit new_import_path

    # Pending CSV-style imports default the dialog to the Raw Data tab; Actual lives under Financial Tools.
    click_on "Financial Tools"
    click_on "Import from Actual Budget"

    within_testid("import-tabs") do
      click_on "Copy & Paste"
    end

    fill_in "import[raw_file_str]", with: file_fixture("imports/actual.csv").read

    find_field("import[raw_file_str]").find(:xpath, "./ancestor::form").click_button("Upload CSV")

    click_on "Apply configuration"

    click_on "Next step"

    assert_selector "h1", text: "Assign your categories"
    click_on "Next"

    assert_selector "h1", text: "Assign your accounts"
    click_on "Next"

    click_on "Publish import"

    assert_text "Import in progress"

    perform_enqueued_jobs

    click_on "Check status"

    assert_text "Import successful"

    click_on "Back to dashboard"
  end

  test "ynab import" do
    visit new_import_path

    # Pending CSV-style imports default the dialog to the Raw Data tab; YNAB lives under Financial Tools.
    click_on "Financial Tools"
    click_on "Import from YNAB"

    within_testid("import-tabs") do
      click_on "Copy & Paste"
    end

    fill_in "import[raw_file_str]", with: file_fixture("imports/ynab.csv").read

    find_field("import[raw_file_str]").find(:xpath, "./ancestor::form").click_button("Upload CSV")

    click_on "Apply configuration"

    click_on "Next step"

    assert_selector "h1", text: "Assign your categories"
    click_on "Next"

    assert_selector "h1", text: "Assign your accounts"
    click_on "Next"

    click_on "Publish import"

    assert_text "Import in progress"

    perform_enqueued_jobs

    click_on "Check status"

    assert_text "Import successful"

    click_on "Back to dashboard"
  end

  test "monarch import" do
    visit new_import_path

    click_on "Financial Tools"
    click_on "Import from Monarch"

    attach_file "import[balances_file]", file_fixture("imports/monarch_balances.csv")
    attach_file "import[transactions_file]", file_fixture("imports/monarch_transactions.csv")
    click_on "Upload exports"

    assert_selector "h1", text: "Check each Monarch account"
    find("select[aria-label='Type of Card']").select("Loan")
    click_toggle "Old Savings is open"
    assert_selector "td", text: "Closed"
    click_toggle "Transactions for every account"
    assert_no_selector "input[type=checkbox][data-checkbox-group=transactions]:checked", visible: :all
    click_on "Review import"

    # The account choices form opts out of Turbo, so this is a full page load.
    # Wait for the new URL before reading any text: Chrome can fail to read the
    # outgoing page's h1 with an error Capybara does not retry.
    assert_current_path import_path(MonarchImport.where(family: @user.family).sole)
    assert_selector "h1", text: "Confirm your import data"
    click_on "Publish import"

    assert_text "Import in progress"
    perform_enqueued_jobs
    click_on "Check status"
    assert_text "Import successful"

    accounts = @user.family.accounts
    assert_equal "Loan", accounts.find_by!(name: "Card").accountable_type
    assert accounts.find_by!(name: "Old Savings").disabled?
    assert_equal 0, accounts.where(name: %w[Checking Card]).joins(:entries).where(entries: { entryable_type: "Transaction" }).count
  end

  private
    # DS::Toggle hides its checkbox; people click the switch, its label.
    def click_toggle(aria_label)
      find("input[aria-label='#{aria_label}']", visible: :all).find(:xpath, "following-sibling::label").click
    end
end
