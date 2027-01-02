require "application_system_test_case"

# Closing a dialog throws away what was typed in it, so a dialog with unsaved
# entries asks first.
class DialogUnsavedEntriesTest < ApplicationSystemTestCase
  setup do
    sign_in users(:family_admin)
    visit transactions_url
  end

  test "a dialog nothing was typed in closes without asking" do
    open_new_transaction
    find("input[name='entry[amount]']").click
    press_escape
    assert_no_selector "dialog[open]"

    open_new_transaction
    find("input[name='entry[amount]']").set("12").send_keys(:backspace, :backspace)
    press_escape
    assert_no_selector "dialog[open]"
  end

  test "tabbing through filled-in fields is not an entry" do
    entry = create_drawer_entry
    entry.split!([ { name: "Groceries", amount: 7.5 }, { name: "Household", amount: 4.5 } ])

    [ edit_transaction_split_path(entry), edit_depository_path(accounts(:depository)) ].each do |path|
      visit path
      fields = all("dialog[open] form input[type='text'], dialog[open] form input[type='number']", minimum: 2)
      fields.each { |field| field.click.send_keys(:tab) }

      press_escape
      press_escape if has_selector?("dialog[open] [role='listbox']", wait: 0)
      assert_no_question
      assert_no_selector "dialog[open]"
    end
  end

  test "Escape asks every time, and never closes the dialog by itself" do
    open_new_transaction
    type_amount

    3.times do
      press_escape
      assert_question
      assert_equal I18n.t("ds.dialog.discard.cancel"), evaluate_script("document.activeElement.textContent.trim()")

      press_escape
      assert_no_question
      assert_amount_kept
    end
  end

  test "every other way to close asks, Keep editing keeps what was typed, and Discard drops it" do
    open_new_transaction
    type_amount

    click_close_button
    keep_editing
    assert_amount_kept

    click_outside
    keep_editing
    assert_amount_kept

    # What Android's back gesture does.
    execute_script("document.querySelector('#modal dialog').requestClose()")
    keep_editing
    assert_amount_kept

    click_close_button
    discard
    assert_no_selector "dialog[open]"

    open_new_transaction
    assert_equal "", find("input[name='entry[amount]']").value
  end

  # What assistive technology sends: clicks with no pointer or key press.
  test "an entry made by clicks alone counts" do
    open_new_transaction
    find("[data-category-select-target='button']").execute_script("this.click()")
    find("[data-category-select-target='option']", text: categories(:income).name).execute_script("this.click()")

    execute_script("document.querySelector('#modal dialog').requestClose()")
    assert_question
  end

  # A checkbox or radio has already changed by the time its click is heard.
  test "a checkbox or radio changed by a click alone counts" do
    open_binance_account_choice
    find("input[name='binance_account_id']", match: :first).execute_script("this.click()")
    execute_script("document.querySelector('#modal dialog').requestClose()")
    discard
    assert_no_selector "dialog[open]"

    visit merge_categories_path
    find("dialog[open] input[name='source_ids[]']", match: :first).execute_script("this.click()")
    execute_script("document.querySelector('dialog[open]').requestClose()")
    assert_question
  end

  test "a dialog whose save was refused still asks" do
    open_new_transaction
    type_amount
    # The browser would stop this one itself; the server refuses it too.
    execute_script(<<~JS)
      const dialog = document.querySelector("#modal dialog");
      dialog.dataset.before = "";
      dialog.querySelector("form").noValidate = true;
      dialog.querySelector("input[name='entry[date]']").value = "";
    JS
    click_on I18n.t("transactions.form.submit")
    assert_selector "#modal dialog[open]:not([data-before])"

    press_escape
    keep_editing

    # Sent again as it is, and refused again.
    end_submit success: false
    press_escape
    assert_question
  end

  # New accounts are sent by the browser itself, so the errors come as a page.
  test "a dialog whose save was refused still asks after a full page load" do
    visit new_depository_path
    find("input[name='account[balance]']").set("250")
    execute_script("document.querySelector('dialog[open] form').noValidate = true")
    find("dialog[open] form button[type='submit'], dialog[open] form input[type='submit']").click
    assert_current_path depositories_path
    assert_equal 250, find("dialog[open] input[name='account[balance]']").value.to_f

    press_escape
    keep_editing
    assert leave_warning?
  end

  test "a new balance is unsaved until its preview is confirmed and accepted" do
    account = accounts(:depository)
    taken, entry = [ 9, 8 ].map do |days|
      account.entries.create!(name: "Balance", date: days.days.ago, amount: 100, currency: "USD", entryable: Valuation.new(kind: "reconciliation"))
    end
    visit account_url(account)
    execute_script("Turbo.visit(arguments[0], { frame: 'drawer' })", valuation_path(entry))
    find("dialog[open] input[name='entry[amount]']").set("120")
    find("dialog[open] input[name='entry[date]']").set(taken.date)
    click_on I18n.t("valuations.show.update_value")
    assert_selector "#modal dialog[open]"

    press_escape
    assert_no_selector "#modal dialog[open]"
    press_escape
    keep_editing

    # The date already has a balance, so the server refuses this one.
    click_on I18n.t("valuations.show.update_value")
    within("#modal dialog[open]") { find("[type='submit']").click }
    assert_no_selector "#modal dialog[open]"
    assert_field "entry[date]", with: taken.date.iso8601
    press_escape
    assert_question
  end

  test "a change undone after a refused save is not an entry" do
    open_new_transaction
    type_amount
    end_submit success: false
    find("input[name='entry[amount]']").send_keys([ :control, "a" ], :backspace)

    press_escape
    assert_no_question
    assert_no_selector "dialog[open]"
  end

  test "a dialog that takes the place of a refused one starts afresh" do
    open_new_transaction
    type_amount
    end_submit success: false
    execute_script(<<~JS)
      const dialog = document.querySelector("#modal dialog");
      const other = dialog.cloneNode(true);
      other.removeAttribute("open");
      other.dataset.other = "";
      dialog.replaceWith(other);
    JS
    assert_selector "#modal dialog[open][data-other]"

    press_escape
    assert_no_question
    assert_no_selector "dialog[open]"
  end

  test "a Cancel link asks, then goes where it leads" do
    visit new_simplefin_item_url
    find("input[name='simplefin_item[setup_token]']").set("token")

    click_on I18n.t("simplefin_items.new.cancel")
    keep_editing
    assert_current_path new_simplefin_item_path

    click_on I18n.t("simplefin_items.new.cancel")
    discard
    assert_current_path accounts_path
  end

  test "a link that leaves the page asks only when something was entered, then goes where it leads" do
    open_binance_account_choice
    find("input[name='binance_account_id']", match: :first).click

    click_on I18n.t("binance_items.select_existing_account.cancel")
    keep_editing
    assert_current_path transactions_path
    assert find("input[name='binance_account_id']", match: :first).checked?

    click_on I18n.t("binance_items.select_existing_account.cancel")
    discard
    assert_current_path accounts_path

    visit transactions_url
    open_binance_account_choice
    click_on I18n.t("binance_items.select_existing_account.cancel")
    assert_current_path accounts_path
  end

  test "refreshing or closing the page warns only while there are unsaved entries" do
    open_new_transaction
    assert_not leave_warning?

    type_amount
    assert leave_warning?

    click_close_button
    discard
    assert_no_selector "dialog[open]"
    assert_not leave_warning?
  end

  test "refreshing still warns after a save was called off at its confirmation" do
    holdings(:one).update!(cost_basis: 5, cost_basis_source: "manual")
    open_holding_drawer
    find("[data-drawer-cost-basis-target='opener']").click
    find("[data-cost-basis-form-target='perShare']").set("20")
    click_on I18n.t("holdings.cost_basis_cell.save")

    assert_selector "#confirm-dialog[open]", text: I18n.t("holdings.cost_basis_cell.overwrite_confirm_title")
    press_escape
    assert_no_question
    assert leave_warning?
  end

  test "a link that keeps the page open does not ask" do
    entry = create_drawer_entry
    entry.transaction.attachments.attach(io: StringIO.new("%PDF-1.4"), filename: "receipt.pdf", content_type: "application/pdf")
    visit transaction_url(entry)
    find("dialog summary", text: /#{I18n.t("transactions.show.attachments")}/i).click
    find("dialog input[type='file']", visible: :all)
      .attach_file(file_fixture("test.txt"), make_visible: true)
    assert leave_warning?

    execute_script(<<~JS)
      document.querySelector("dialog input[type='file']").form.insertAdjacentHTML("beforeend", `
        <a href="/accounts" data-turbo-frame="_top" target="_blank">New tab</a>
        <a href="#details" data-turbo-frame="_top">Same page</a>`);
      window.addEventListener("click", (event) => event.preventDefault());
    JS

    [ find_link("New tab"), find_link("Same page"), find("a[href*='disposition=attachment']") ].each do |link|
      link.click
      assert_no_question
      assert leave_warning?
    end
  end

  # The form is sent by the browser itself, which leaves the page to do so.
  test "saving a form that Turbo does not send does not warn" do
    visit new_invitation_path
    find("input[name='invitation[email]']").set("new-member@example.com")
    assert leave_warning?

    execute_script(<<~JS)
      window.addEventListener("beforeunload", (event) => {
        sessionStorage.setItem("warned", event.defaultPrevented);
      });
    JS
    click_on I18n.t("invitations.new.submit")

    assert_no_selector "dialog[open]"
    assert_equal "false", evaluate_script("sessionStorage.getItem('warned')")
  end

  test "saving never asks" do
    open_new_transaction
    find("input[name='entry[name]']", visible: :all)
    type_amount
    find("#modal .combobox input[role='combobox']").set("Lunch")
    select_account
    click_on I18n.t("transactions.form.submit")

    assert_no_selector "dialog[open]"
    assert_text I18n.t("transactions.create.success", default: "Transaction created")
  end

  test "a save that worked after a refused one leaves nothing to ask about" do
    open_new_transaction
    type_amount
    end_submit success: false
    press_escape
    keep_editing

    end_submit success: true
    press_escape
    assert_no_question
    assert_no_selector "dialog[open]"
  end

  test "sending one form of a drawer makes no entry, and leaves those in its other forms unsaved" do
    open_holding_drawer
    sync_without_connection
    press_escape
    assert_no_question
    assert_no_selector "dialog[open]"

    open_holding_drawer
    find("[data-drawer-cost-basis-target='opener']").click
    find("[data-cost-basis-form-target='perShare']").set("20")

    Security.any_instance.stubs(:import_provider_prices).returns([ 0, "No prices today" ])
    Security.any_instance.stubs(:import_provider_details)
    click_on I18n.t("holdings.show.market_data_sync_button")
    assert_text "No prices today"
    press_escape
    keep_editing

    sync_without_connection
    press_escape
    keep_editing
    assert_equal 20, find("[data-cost-basis-form-target='perShare']").value.to_f
  end

  # Closing one only hides it, so there is nothing to discard.
  test "a dialog that is part of the page closes without asking" do
    visit settings_preferences_path
    find("[data-action='currency-preferences#open']").click
    within("dialog[open]") { first("input[type='checkbox']:not([disabled])").click }

    press_escape
    assert_no_selector "dialog[open]"
  end

  test "a drawer that saves as you type closes without asking" do
    entry = create_drawer_entry
    visit transaction_url(entry)
    find("textarea[name='entry[notes]']", visible: :all)
    execute_script("document.querySelectorAll('dialog details').forEach((el) => { el.open = true })")
    find("textarea[name='entry[notes]']").set("Lunch with Sam")

    press_escape
    assert_no_selector "dialog[open]"
  end

  private
    def open_new_transaction
      click_on I18n.t("transactions.index.new_transaction")
      assert_selector "#modal dialog[open]"
    end

    def type_amount
      find("input[name='entry[amount]']").set("12")
    end

    def assert_amount_kept
      assert_equal 12, find("#modal dialog[open] input[name='entry[amount]']").value.to_f
    end

    def select_account
      find("#account_id_trigger").click
      find("[role='option']", text: accounts(:depository).name).click
    end

    def create_drawer_entry
      accounts(:depository).entries.create!(name: "Lunch", date: Date.current, amount: 12, currency: "USD", entryable: Transaction.new)
    end

    def open_holding_drawer
      visit holding_path(holdings(:one))
      assert_selector "dialog[open]"
    end

    def sync_without_connection
      execute_script("document.addEventListener('turbo:submit-end', () => { document.body.dataset.submitEnded = '' }, { once: true })")
      go_offline true
      click_on I18n.t("holdings.show.market_data_sync_button")
      assert_selector "body[data-submit-ended]"
    ensure
      go_offline false
    end

    def go_offline(offline)
      page.driver.browser.execute_cdp("Network.enable")
      page.driver.browser.execute_cdp("Network.emulateNetworkConditions", offline: offline, latency: 0, downloadThroughput: -1, uploadThroughput: -1)
    end

    def open_binance_account_choice
      path = select_existing_account_binance_items_path(account_id: accounts(:crypto).id)
      execute_script("Turbo.visit(arguments[0], { frame: 'modal' })", path)
      assert_selector "#modal dialog[open] input[name='binance_account_id']"
    end

    # Whether the browser would ask before a refresh. The driver answers the real
    # warning by itself, so this reads what the page asks for.
    def leave_warning?
      evaluate_script("!window.dispatchEvent(new Event('beforeunload', { cancelable: true }))")
    end

    # What Turbo reports when the answer leaves the dialog open.
    def end_submit(success:)
      execute_script(<<~JS, success)
        document.querySelector("#modal dialog form").dispatchEvent(
          new CustomEvent("turbo:submit-end", { bubbles: true, detail: { success: arguments[0] } })
        );
      JS
    end

    # To the page, not to an element, so a dialog that wrongly closed fails the
    # assertion after it.
    def press_escape
      page.driver.browser.action.send_keys(:escape).perform
    end

    def click_close_button
      within("#modal dialog") { find("button[aria-label='#{I18n.t("ds.dialog.close")}']").click }
    end

    def click_outside
      page.driver.browser.action.move_to_location(5, 5).click.perform
    end

    def assert_question
      assert_selector "#confirm-dialog[open]", text: I18n.t("ds.dialog.discard.title")
    end

    def assert_no_question
      assert_no_selector "#confirm-dialog[open]"
    end

    def keep_editing
      assert_question
      within("#confirm-dialog") { click_on I18n.t("ds.dialog.discard.cancel") }
      assert_no_question
    end

    def discard
      assert_question
      within("#confirm-dialog") { click_on I18n.t("ds.dialog.discard.confirm") }
    end
end
