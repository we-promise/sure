require "application_system_test_case"

class AccountManualOrderTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(default_account_order: "manual")
    sign_in @user
  end

  test "moving an account with the keyboard saves the new order" do
    checking = accounts(:depository)
    plaid = accounts(:connected)

    visit account_path(checking)
    open_groups_before = open_group_count

    within_testid("account-sidebar-tabs") do
      assert_equal [ checking.id, plaid.id ], visible_depository_ids.first(2)
      assert_no_selector "[data-sortable-list-target='item'] button", visible: true

      start_sort_mode

      handle = find("[data-sortable-list-target='item'][data-sortable-list-id='#{plaid.id}'] button")
      handle.send_keys(:enter)
      handle.send_keys(:up)
      handle.send_keys(:enter)

      assert_equal [ plaid.id, checking.id ], visible_depository_ids.first(2)
    end

    assert_eventually { @user.reload.manual_account_order["depository"]&.first(2) == [ plaid.id, checking.id ] }

    within_testid("account-sidebar-tabs") do
      click_button I18n.t("accounts.sidebar.sort_mode.done")
      assert_no_selector "[data-sortable-list-target='item'] button", visible: true
    end
    # Groups opened for sort mode close again.
    assert_equal open_groups_before, open_group_count

    visit account_path(checking)
    within_testid("account-sidebar-tabs") do
      assert_equal [ plaid.id, checking.id ], visible_depository_ids.first(2)
    end
  end

  test "leaving sort mode saves a row still held with the keyboard" do
    checking = accounts(:depository)
    plaid = accounts(:connected)

    visit account_path(checking)

    within_testid("account-sidebar-tabs") do
      start_sort_mode

      handle = find("[data-sortable-list-target='item'][data-sortable-list-id='#{plaid.id}'] button")
      handle.send_keys(:enter)
      handle.send_keys(:up)

      click_button I18n.t("accounts.sidebar.sort_mode.done")
    end

    assert_eventually { @user.reload.manual_account_order["depository"]&.first(2) == [ plaid.id, checking.id ] }
  end

  test "following an account link saves a row still held with the keyboard" do
    checking = accounts(:depository)
    plaid = accounts(:connected)

    visit account_path(checking)

    within_testid("account-sidebar-tabs") do
      start_sort_mode

      handle = find("[data-sortable-list-target='item'][data-sortable-list-id='#{plaid.id}'] button")
      handle.send_keys(:enter)
      handle.send_keys(:up)

      find("[data-sortable-list-target='item'][data-sortable-list-id='#{plaid.id}'] a[href='#{account_path(plaid)}']").click
    end

    assert_current_path account_path(plaid)
    assert_eventually { @user.reload.manual_account_order["depository"]&.first(2) == [ plaid.id, checking.id ] }
    within_testid("account-sidebar-tabs") do
      assert_equal [ plaid.id, checking.id ], visible_depository_ids.first(2)
    end
  end

  test "leaving sort mode keeps focus in the sidebar when no sort toggle is visible" do
    visit account_path(accounts(:depository))

    within_testid("account-sidebar-tabs") do
      start_sort_mode
    end

    # Like a tab that renders no sort toggle: nothing visible to return to.
    page.execute_script(<<~JS)
      document.querySelectorAll("[data-account-sort-mode-target='toggle']").forEach((toggle) => {
        toggle.style.display = "none";
      });
    JS

    within_testid("account-sidebar-tabs") do
      click_button I18n.t("accounts.sidebar.sort_mode.done")
    end

    assert evaluate_script(<<~JS), "focus fell back to the page body"
      document.activeElement.closest("[data-controller~='account-sort-mode']") !== null
    JS
  end

  test "a stalled save times out and reloads the saved order" do
    checking = accounts(:depository)
    plaid = accounts(:connected)

    visit account_path(checking)

    # Order saves never answer, like a dropped mobile connection; they only
    # end when the caller aborts them. Page loads still go through.
    page.execute_script(<<~JS)
      window.realFetch = window.fetch;
      window.fetch = (url, options = {}) => {
        if (!String(url).includes("/accounts/reorder")) return window.realFetch(url, options);
        return new Promise((resolve, reject) => {
          options.signal?.addEventListener("abort", () => reject(options.signal.reason));
        });
      };
      document.querySelectorAll("[data-controller~='sortable-list']").forEach((list) => {
        list.setAttribute("data-sortable-list-save-timeout-value", "1500");
      });
    JS

    within_testid("account-sidebar-tabs") do
      start_sort_mode

      handle = find("[data-sortable-list-target='item'][data-sortable-list-id='#{plaid.id}'] button")
      handle.send_keys(:enter)
      handle.send_keys(:up)
      handle.send_keys(:enter)

      assert_equal [ plaid.id, checking.id ], visible_depository_ids.first(2)
    end

    # The failed save reloads the page, which shows the order actually saved.
    # The reload renders the whole page, which can take several seconds on CI.
    assert_eventually(timeout: 15) do
      within_testid("account-sidebar-tabs") { visible_depository_ids.first(2) == [ checking.id, plaid.id ] }
    end

    assert_nil @user.reload.manual_account_order["depository"]
  end

  test "a move is mirrored in the other sidebar tabs" do
    checking = accounts(:depository)
    plaid = accounts(:connected)

    visit account_path(checking)

    within_testid("account-sidebar-tabs") do
      start_sort_mode

      handle = find("[data-sortable-list-target='item'][data-sortable-list-id='#{plaid.id}'] button")
      handle.send_keys(:enter)
      handle.send_keys(:up)
      handle.send_keys(:enter)
    end

    lists = all("[data-sortable-list-url-value='#{reorder_accounts_path(group: "depository")}']", visible: :all)
    assert_operator lists.size, :>, 1
    lists.each do |list|
      ids = list.all("[data-sortable-list-target='item']", visible: :all).map { |item| item["data-sortable-list-id"] }
      assert_equal [ plaid.id, checking.id ], ids.first(2)
    end
  end

  test "a sync refresh waits while a row is held, even after focus left it" do
    checking = accounts(:depository)
    plaid = accounts(:connected)

    visit account_path(checking)

    within_testid("account-sidebar-tabs") do
      start_sort_mode

      handle = find("[data-sortable-list-target='item'][data-sortable-list-id='#{plaid.id}'] button")
      handle.send_keys(:enter)
      handle.send_keys(:up)
    end

    # The toast a finished sync broadcasts; it would morph-refresh the page.
    # Focus has moved on, as after a touch drag or a click elsewhere.
    page.execute_script(<<~JS)
      document.activeElement.blur();
      const toast = document.createElement("div");
      toast.dataset.controller = "sync-toast";
      toast.dataset.syncToastAutoRefreshDelayValue = "100";
      document.body.appendChild(toast);
    JS
    sleep 1

    within_testid("account-sidebar-tabs") do
      assert_equal [ plaid.id, checking.id ], visible_depository_ids.first(2)
      click_button I18n.t("accounts.sidebar.sort_mode.done")
    end

    assert_eventually { @user.reload.manual_account_order["depository"]&.first(2) == [ plaid.id, checking.id ] }
  end

  test "the sidebar settings expand and collapse the current tab's groups" do
    visit account_path(accounts(:depository))
    settings_label = I18n.t("accounts.sidebar.settings.title")

    within_testid("account-sidebar-tabs") do
      within("[role='tabpanel']", visible: true) do
        find("button[aria-label='#{settings_label}']").click
        click_button I18n.t("accounts.sidebar.expand_all")
        assert_no_selector "[data-group-key] > details:not([open])"

        find("button[aria-label='#{settings_label}']").click
        click_button I18n.t("accounts.sidebar.collapse_all")
        assert_no_selector "[data-group-key] > details[open]"
      end
    end
  end

  test "an account can be hidden and restored through the sidebar dialog" do
    account = accounts(:connected)
    row = "[data-sortable-list-target='item'][data-sortable-list-id='#{account.id}']"
    checkbox = "sidebar_show_#{account.id}"
    visit account_path(accounts(:depository))

    within_testid("account-sidebar-tabs") do
      assert_selector row
      find("button[aria-label='#{I18n.t("accounts.sidebar.settings.title")}']", visible: true).click
      click_link I18n.t("accounts.sidebar.settings.hide_accounts")
    end
    within "dialog[open]" do
      uncheck checkbox
      click_button I18n.t("accounts.sidebar_visibility.save")
    end
    assert_no_selector "dialog[open]"

    within_testid("account-sidebar-tabs") do
      assert_no_selector row
      find("button[aria-label='#{I18n.t("accounts.sidebar.settings.title")}']", visible: true).click
      click_link I18n.t("accounts.sidebar.settings.hide_accounts_count", count: 1)
    end
    within "dialog[open]" do
      check checkbox
      click_button I18n.t("accounts.sidebar_visibility.save")
    end
    assert_no_selector "dialog[open]"
    within_testid("account-sidebar-tabs") { assert_selector row }
  end

  test "starting sort mode twice still restores temporarily opened groups" do
    visit account_path(accounts(:depository))
    open_groups_before = open_group_count

    within_testid("account-sidebar-tabs") do
      start_sort_mode
      start_sort_mode
      click_button I18n.t("accounts.sidebar.sort_mode.done")
      assert_no_selector "[data-sortable-list-target='item'] button", visible: true
    end

    assert_equal open_groups_before, open_group_count
  end

  test "only groups the user opens or closes are remembered" do
    visit account_path(accounts(:depository))

    within_testid("account-sidebar-tabs") do
      assert_selector "details[open]"
      start_sort_mode
      click_button I18n.t("accounts.sidebar.sort_mode.done")
      assert_no_selector "[data-sortable-list-target='item'] button", visible: true
    end
    # Toggle events fire after the script that caused them.
    sleep 0.3
    assert_empty remembered_groups

    within_testid("account-sidebar-tabs") do
      find("details[open] > summary", match: :first).click
    end
    assert_eventually { remembered_groups.values == [ false ] }

    visit account_path(accounts(:depository))
    within_testid("account-sidebar-tabs") { assert_no_selector "details[open]" }
  end

  test "an order picked with no connection goes back to the saved one" do
    @user.update!(default_account_order: "name_asc")
    visit account_path(accounts(:depository))
    fail_requests_to "/accounts/sidebar_order"

    within_testid("account-sidebar-tabs") do
      pick_order "name_desc"
      assert_eventually { visible_depository_ids == name_order }
    end
    assert_text I18n.t("layouts.shared.notification_tray.order_save_failed")
    assert_equal "name_asc", @user.reload.default_account_order
  end

  test "a newer order is still saved when an earlier one stalls" do
    @user.update!(default_account_order: "name_asc")
    visit account_path(accounts(:depository))
    stall_first_order_save

    within_testid("account-sidebar-tabs") do
      pick_order "balance_desc"
      pick_order "name_desc"
      assert_eventually(timeout: 15) { @user.reload.default_account_order == "name_desc" }
      assert_equal name_order.reverse, visible_depository_ids
    end
  end

  test "a stalled order goes back to the saved one without reloading the page" do
    @user.update!(default_account_order: "name_asc")
    visit account_path(accounts(:depository))
    stall_first_order_save
    page.execute_script("document.body.dataset.sameRender = 'yes'")

    within_testid("account-sidebar-tabs") do
      pick_order "name_desc"
      assert_equal name_order.reverse, visible_depository_ids
    end

    assert_text I18n.t("layouts.shared.notification_tray.order_save_failed")
    within_testid("account-sidebar-tabs") { assert_equal name_order, visible_depository_ids }
    assert_equal "yes", evaluate_script("document.body.dataset.sameRender")
  end

  test "an order save that stalls leaves a page opened since then alone" do
    @user.update!(default_account_order: "name_asc")
    visit account_path(accounts(:depository))
    stall_first_order_save

    within_testid("account-sidebar-tabs") { pick_order "name_desc" }
    page.execute_script("window.Turbo.visit(arguments[0])", account_path(accounts(:connected)))
    assert_current_path account_path(accounts(:connected)), ignore_query: true
    page.execute_script("document.body.dataset.sameRender = 'yes'")

    assert_eventually { evaluate_script("window.stalledSaveEnded === true") }
    sleep 0.5
    assert_equal "yes", evaluate_script("document.body.dataset.sameRender")
    assert_no_text I18n.t("layouts.shared.notification_tray.order_save_failed")
  end

  test "a row held while the picked order fails to save is still dropped into the custom order" do
    families(:dylan_family).accounts.create!(name: "Zebra", currency: "USD", balance: 0, accountable: Depository.new, owner: @user)
    custom_order = name_order.reverse
    held = name_order.second
    @user.update_manual_account_order("depository", custom_order)
    @user.update!(default_account_order: "name_asc")
    visit account_path(accounts(:depository))
    stall_first_order_save

    within_testid("account-sidebar-tabs") do
      pick_order "manual"
      assert_equal custom_order, visible_depository_ids
    end
    drag_event("dragstart", held)
    assert_text I18n.t("layouts.shared.notification_tray.order_save_failed")
    drag_event("drop", held)
    drag_event("dragend", held)

    dropped_order = [ held ] + (custom_order - [ held ])
    assert_eventually { @user.reload.manual_account_order["depository"] == dropped_order }
    within_testid("account-sidebar-tabs") { assert_equal dropped_order, visible_depository_ids }
  end

  test "a move that can't be saved goes back to the order picked before it" do
    checking = accounts(:depository)
    plaid = accounts(:connected)
    @user.update_manual_account_order("depository", [ plaid.id, checking.id ])
    @user.update!(default_account_order: "name_asc")
    visit account_path(checking)
    fail_requests_to "/accounts/reorder"

    within_testid("account-sidebar-tabs") do
      assert_equal [ checking.id, plaid.id ], visible_depository_ids.first(2)
      pick_order "manual"
      assert_equal [ plaid.id, checking.id ], visible_depository_ids.first(2)

      handle = find("[data-sortable-list-target='item'][data-sortable-list-id='#{checking.id}'] button")
      handle.send_keys(:enter)
      handle.send_keys(:up)
      handle.send_keys(:enter)
    end

    assert_text I18n.t("layouts.shared.notification_tray.order_save_failed")
    within_testid("account-sidebar-tabs") do
      assert_equal [ plaid.id, checking.id ], visible_depository_ids.first(2)
    end
  end

  test "a drag outside sort mode does not move a row" do
    checking = accounts(:depository)
    plaid = accounts(:connected)

    visit account_path(checking)

    # Like dragging an account logo or selected text: the drag starts inside
    # a row that is not draggable and is dropped at the top of the list.
    page.execute_script(<<~JS, plaid.id)
      const row = document.querySelector(`[data-sortable-list-target='item'][data-sortable-list-id='${arguments[0]}']`);
      const list = row.closest("[data-controller~='sortable-list']");
      const dataTransfer = new DataTransfer();
      row.querySelector("a").dispatchEvent(new DragEvent("dragstart", { bubbles: true, dataTransfer }));
      list.dispatchEvent(new DragEvent("dragover", { bubbles: true, cancelable: true, dataTransfer, clientY: 0 }));
      list.dispatchEvent(new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer, clientY: 0 }));
    JS

    within_testid("account-sidebar-tabs") do
      assert_equal [ checking.id, plaid.id ], visible_depository_ids.first(2)
    end
    assert_nil @user.reload.manual_account_order["depository"]
  end

  private
    def open_group_count
      evaluate_script("document.querySelectorAll(\"[data-testid='account-sidebar-tabs'] details[open]\").length")
    end

    def visible_depository_ids
      list = all("[data-sortable-list-url-value='#{reorder_accounts_path(group: "depository")}']", visible: true).first
      list.all("[data-sortable-list-target='item']").map { |item| item["data-sortable-list-id"] }
    end

    def assert_eventually(timeout: 5)
      deadline = Time.current + timeout
      until yield
        flunk "condition not met within #{timeout}s" if Time.current > deadline
        sleep 0.1
      end
      pass
    end

    def remembered_groups
      JSON.parse(evaluate_script("localStorage.getItem('accountSidebarGroupState')") || "{}")
    end

    def name_order
      @user.accessible_accounts.visible.where(accountable_type: "Depository")
        .sort_by { |account| [ NameSortKey.for(account.name), account.id ] }.map(&:id)
    end

    def pick_order(order)
      find("button[aria-label='#{I18n.t("accounts.sidebar.settings.title")}']", visible: true).click
      click_button I18n.t("accounts.sidebar.settings.orders.#{order}")
    end

    # One step of a mouse drag of an account's row; a drop lands at the top of its list.
    def drag_event(type, account_id)
      page.execute_script(<<~JS, type, account_id)
        const rows = document.querySelectorAll(`[data-sortable-list-target='item'][data-sortable-list-id='${arguments[1]}']`);
        const row = Array.from(rows).find((candidate) => candidate.offsetParent !== null);
        row.dispatchEvent(new DragEvent(arguments[0], { bubbles: true, cancelable: true, dataTransfer: new DataTransfer(), clientY: 0 }));
      JS
    end

    # The first save of a picked order never answers; it ends when it times out.
    def stall_first_order_save
      page.execute_script(<<~JS)
        const realFetch = window.fetch;
        let orderSaves = 0;
        window.fetch = (url, options = {}) => {
          if (!String(url).includes("/accounts/sidebar_order") || orderSaves++ > 0) return realFetch(url, options);
          return new Promise((resolve, reject) => {
            options.signal?.addEventListener("abort", () => {
              window.stalledSaveEnded = true;
              reject(options.signal.reason);
            });
          });
        };
        document.querySelectorAll("[data-controller~='account-sort-mode']").forEach((sidebar) => {
          sidebar.setAttribute("data-account-sort-mode-save-timeout-value", "3000");
        });
      JS
    end

    def fail_requests_to(path)
      page.execute_script(<<~JS, path)
        const path = arguments[0];
        const realFetch = window.fetch;
        window.fetch = (url, options) =>
          String(url).includes(path) ? Promise.reject(new TypeError("Failed to fetch")) : realFetch(url, options);
      JS
    end

    # Sort mode starts from the sidebar settings menu.
    def start_sort_mode
      find("button[aria-label='#{I18n.t("accounts.sidebar.settings.title")}']", visible: true).click
      click_button I18n.t("accounts.sidebar.settings.reorder")
    end
end
