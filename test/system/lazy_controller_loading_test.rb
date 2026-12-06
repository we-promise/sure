require "application_system_test_case"

class LazyControllerLoadingTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    sign_in @user
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
  end

  test "reconciles transfer-match method change made before connect and preserves enabled button when target is morphed away" do
    outflow = create_transaction(amount: 100, account: accounts(:depository), name: "Transfer out")
    create_transaction(amount: -100, account: accounts(:investment), name: "Transfer in")

    visit new_transaction_transfer_match_path(outflow)

    assert_selector "form[data-controller='transfer-match'] button[type='submit']:not([disabled])"

    page.execute_script(<<~JS)
      const form = document.querySelector("form[data-controller='transfer-match']");
      form.removeAttribute("data-controller");
    JS
    assert_selector "body" do
      page.evaluate_script(<<~JS)
        (() => {
          const form = document.querySelector("select[data-transfer-match-target='method']").closest("form");
          return window.Stimulus.getControllerForElementAndIdentifier(form, "transfer-match") === null;
        })()
      JS
    end

    # When Turbo Morph drops conditional target/controller attributes, the live button stays enabled.
    assert_selector "button[type='submit'][data-transfer-match-target='submit']:not([disabled])"

    # Simulate SSR pre-connect disabled button + method selection before controller connects.
    page.execute_script(<<~JS)
      const select = document.querySelector("select[data-transfer-match-target='method']");
      const form = select.closest("form");
      form.querySelector("button[type='submit'][data-transfer-match-target='submit']").disabled = true;
      select.value = "new";
      form.setAttribute("data-controller", "transfer-match");
    JS

    assert_selector "button[type='submit'][data-transfer-match-target='submit']:not([disabled])"
    assert_selector "[data-transfer-match-target='newSelect']:not(.hidden)"
    assert_selector "[data-transfer-match-target='existingSelect'].hidden", visible: :all
  end

  test "reconciles budget auto-fill toggle made before budget-form connects and keeps button enabled if target is removed" do
    budget = budgets(:one)
    # Create historical transactions so estimated_income and estimated_spending are present
    last_month = budget.start_date - 1.month
    create_transaction(amount: -5000, account: accounts(:depository), date: last_month + 5.days, name: "Salary")
    create_transaction(amount: 1200, account: accounts(:depository), date: last_month + 6.days, name: "Rent")

    visit edit_budget_path(budget)
    assert_selector "input#auto_fill", visible: :all
    assert_selector "button[type='submit'][data-budget-form-target='submit']:not([disabled])"

    page.execute_script(<<~JS)
      const form = document.querySelector("form[data-controller='budget-form']");
      form.removeAttribute("data-controller");
    JS
    assert_selector "body" do
      page.evaluate_script(<<~JS)
        (() => {
          const form = document.getElementById("auto_fill").closest("form");
          return window.Stimulus.getControllerForElementAndIdentifier(form, "budget-form") === null;
        })()
      JS
    end

    # Live submit button must remain enabled after conditional target/controller removal.
    assert_selector "button[type='submit'][data-budget-form-target='submit']:not([disabled])"

    assert_selector "input#auto_fill:not([disabled])", visible: :all

    # Simulate SSR disabled toggle/submit + manual spending edit before budget-form connects.
    page.execute_script(<<~JS)
      const toggle = document.getElementById("auto_fill");
      const form = toggle.closest("form");
      toggle.disabled = true;
      form.querySelector("button[type='submit'][data-budget-form-target='submit']").disabled = true;
      form.querySelector("#budget_budgeted_spending").value = "999.00";
      toggle.checked = true;
      form.setAttribute("data-controller", "budget-form");
    JS

    assert_selector "input#auto_fill:not([disabled])", visible: :all
    assert_selector "button[type='submit'][data-budget-form-target='submit']:not([disabled])"
    assert_equal format("%.2f", budget.estimated_income), find("#budget_expected_income").value
    assert_equal "999.00", find("#budget_budgeted_spending").value
  end

  test "persists category selected before categorize controller connects" do
    @user.family.accounts.each { |a| a.entries.delete_all }
    entry = create_transaction(account: accounts(:depository), name: "Blue Bottle Coffee")
    category = categories(:food_and_drink)

    visit transactions_categorize_path
    assert_selector "select[name='category_id'][data-entry-id='#{entry.id}']"

    page.execute_script(%q(document.querySelector("[data-controller='categorize']").removeAttribute("data-controller")))
    assert_selector "body" do
      page.evaluate_script(<<~JS)
        (() => {
          const root = document.querySelector("[data-categorize-assign-entry-url-value]");
          return window.Stimulus.getControllerForElementAndIdentifier(root, "categorize") === null;
        })()
      JS
    end

    page.execute_script(<<~JS)
      const root = document.querySelector("[data-categorize-assign-entry-url-value]");
      const select = root.querySelector("select[name='category_id']");
      select.value = "#{category.id}";
      root.setAttribute("data-controller", "categorize");
    JS

    assert_no_selector "select[name='category_id'][data-entry-id='#{entry.id}']"
    assert_equal category.id, entry.reload.entryable.category_id
  end

  test "lazy loader defers form submission until ancestor submit action controller registers" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("enable-banking-country")) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "enable-banking-country");
      wrapper.setAttribute("data-action", "submit->enable-banking-country#applyCountry");
      wrapper.innerHTML = `
        <select data-enable-banking-country-target="select">
          <option value="FR">FR</option>
          <option value="DE" selected>DE</option>
        </select>
        <form id="external-test-form">
          <input type="hidden" name="country_code" value="FR">
          <button type="submit">Add Connection</button>
        </form>
      `;

      const form = wrapper.querySelector("form");
      let submitCount = 0;
      const onSubmit = (e) => {
        if (e.target !== form) return;
        e.preventDefault();
        document.removeEventListener("submit", onSubmit);
        submitCount += 1;
        done({
          skipped: false,
          submitCount,
          countryCode: form.querySelector('input[name="country_code"]').value,
          registered: window.Stimulus.router.modulesByIdentifier.has("enable-banking-country")
        });
      };
      document.addEventListener("submit", onSubmit);

      document.body.appendChild(wrapper);
      form.requestSubmit(form.querySelector("button[type='submit']"));
    JS

    assert_not result["skipped"], "Expected enable-banking-country to start unloaded on root_path"
    assert_equal 1, result["submitCount"]
    assert result["registered"]
    assert_equal "DE", result["countryCode"]
  end

  test "lazy loader replays buffered change only to newly loaded controller without double-firing sibling listeners" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("select-all")) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "select-all");
      wrapper.innerHTML = `
        <input type="checkbox" data-select-all-target="selectAll" data-action="change->select-all#toggle">
        <input type="checkbox" data-select-all-target="checkbox">
        <input type="checkbox" data-select-all-target="checkbox">
      `;
      document.body.appendChild(wrapper);

      let siblingListenerCalls = 0;
      const selectAll = wrapper.querySelector("[data-select-all-target='selectAll']");
      selectAll.addEventListener("change", () => {
        siblingListenerCalls += 1;
      });
      wrapper.addEventListener("change", () => {
        siblingListenerCalls += 1;
      });

      selectAll.checked = true;
      selectAll.dispatchEvent(new Event("change", { bubbles: true }));

      const deadline = Date.now() + 5000;
      const poll = () => {
        const boxes = Array.from(wrapper.querySelectorAll("[data-select-all-target='checkbox']"));
        if (boxes.every((box) => box.checked)) {
          done({
            skipped: false,
            allChecked: true,
            siblingListenerCalls,
            registered: window.Stimulus.router.modulesByIdentifier.has("select-all")
          });
        } else if (Date.now() > deadline) {
          done({
            skipped: false,
            allChecked: false,
            siblingListenerCalls,
            registered: window.Stimulus.router.modulesByIdentifier.has("select-all")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected select-all to start unloaded on root_path"
    assert result["registered"]
    assert result["allChecked"]
    # 1 call on selectAll + 1 bubbled call on wrapper from the original user event; 0 extra calls from replay
    assert_equal 2, result["siblingListenerCalls"]
  end

  test "lazy loader replays multi-field pre-connect edits without clobbering later peer-field input" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("cost-basis-form")) {
        done({ skipped: true });
        return;
      }

      const form = document.createElement("form");
      form.setAttribute("data-controller", "cost-basis-form");
      form.setAttribute("data-cost-basis-form-qty-value", "10");
      form.innerHTML = `
        <input type="text" value="100.00" data-cost-basis-form-target="total" data-action="input->cost-basis-form#updatePerShare">
        <input type="text" value="10.00" data-cost-basis-form-target="perShare" data-action="input->cost-basis-form#updateTotal">
        <button type="submit" disabled data-cost-basis-form-target="submit">Save</button>
      `;
      document.body.appendChild(form);

      const total = form.querySelector("[data-cost-basis-form-target='total']");
      const perShare = form.querySelector("[data-cost-basis-form-target='perShare']");

      total.value = "200";
      total.dispatchEvent(new Event("input", { bubbles: true }));
      perShare.value = "25";
      perShare.dispatchEvent(new Event("input", { bubbles: true }));

      const deadline = Date.now() + 5000;
      const poll = () => {
        if (
          window.Stimulus.router.modulesByIdentifier.has("cost-basis-form") &&
          !form.querySelector("button[type='submit']").disabled &&
          total.value === "250.00"
        ) {
          done({
            skipped: false,
            total: total.value,
            perShare: perShare.value,
            registered: true
          });
        } else if (Date.now() > deadline) {
          done({
            skipped: false,
            total: total.value,
            perShare: perShare.value,
            registered: window.Stimulus.router.modulesByIdentifier.has("cost-basis-form")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected cost-basis-form to start unloaded on root_path"
    assert result["registered"]
    assert_equal "25", result["perShare"]
    assert_equal "250.00", result["total"]
  end

  test "lazy loader preserves latest live input after buffered change on the same control" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("cost-basis-form")) {
        done({ skipped: true });
        return;
      }

      const form = document.createElement("form");
      form.setAttribute("data-controller", "cost-basis-form");
      form.setAttribute("data-cost-basis-form-qty-value", "10");
      form.innerHTML = `
        <input type="text" value="100.00" data-cost-basis-form-target="total" data-action="change->cost-basis-form#updatePerShare input->cost-basis-form#updatePerShare">
        <input type="text" value="10.00" data-cost-basis-form-target="perShare" data-action="input->cost-basis-form#updateTotal">
        <button type="submit" disabled data-cost-basis-form-target="submit">Save</button>
      `;
      document.body.appendChild(form);

      const total = form.querySelector("[data-cost-basis-form-target='total']");
      const perShare = form.querySelector("[data-cost-basis-form-target='perShare']");

      // Simulate typing "150", blurring (change), then typing "300" (input) before connect.
      total.value = "150";
      total.dispatchEvent(new Event("input", { bubbles: true }));
      total.dispatchEvent(new Event("change", { bubbles: true }));
      total.value = "300";
      total.dispatchEvent(new Event("input", { bubbles: true }));

      const deadline = Date.now() + 5000;
      const poll = () => {
        if (
          window.Stimulus.router.modulesByIdentifier.has("cost-basis-form") &&
          !form.querySelector("button[type='submit']").disabled
        ) {
          done({
            skipped: false,
            total: total.value,
            perShare: perShare.value,
            registered: true
          });
        } else if (Date.now() > deadline) {
          done({
            skipped: false,
            total: total.value,
            perShare: perShare.value,
            registered: window.Stimulus.router.modulesByIdentifier.has("cost-basis-form")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected cost-basis-form to start unloaded on root_path"
    assert result["registered"]
    assert_equal "300", result["total"]
    assert_equal "30.00", result["perShare"]
  end

  test "privileged and keyboard-critical primitives (select, form-dropdown, clipboard, clickable-row) register eagerly" do
    visit root_path

    result = page.evaluate_script(<<~JS)
      (() => {
        const modules = window.Stimulus.router.modulesByIdentifier;
        return {
          select: modules.has("select"),
          formDropdown: modules.has("form-dropdown"),
          clipboard: modules.has("clipboard"),
          clickableRow: modules.has("clickable-row")
        };
      })()
    JS

    assert result["select"], "Expected select controller to be eagerly registered"
    assert result["formDropdown"], "Expected form-dropdown controller to be eagerly registered"
    assert result["clipboard"], "Expected clipboard controller to be eagerly registered"
    assert result["clickableRow"], "Expected clickable-row controller to be eagerly registered"

    # Verify DS::Select handles ArrowDown and syncs form-dropdown's hidden input immediately.
    keyboard_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "form-dropdown select");
      wrapper.setAttribute("data-action", "dropdown:select->form-dropdown#onSelect");
      wrapper.innerHTML = `
        <input type="hidden" name="target_account_id" value="initial" data-form-dropdown-target="input">
        <button type="button"
                data-select-target="button"
                data-action="click->select#toggle"
                aria-expanded="false">
          <span data-select-target="label">Choose</span>
        </button>
        <div class="hidden opacity-0" data-select-target="menu">
          <div role="listbox" data-select-target="content">
            <div role="option" data-select-target="option" data-action="click->select#select" data-value="a">A</div>
            <div role="option" data-select-target="option" data-action="click->select#select" data-value="b">B</div>
          </div>
        </div>
      `;
      document.body.appendChild(wrapper);

      requestAnimationFrame(() => {
        const button = wrapper.querySelector("[data-select-target='button']");
        button.focus();
        button.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
        const menu = wrapper.querySelector("[data-select-target='menu']");
        const expanded = button.getAttribute("aria-expanded");
        const menuVisible = !menu.classList.contains("hidden");
        wrapper.querySelector("[data-value='b']").click();
        done({
          expanded,
          menuVisible,
          hiddenValue: wrapper.querySelector("input[name='target_account_id']").value
        });
      });
    JS

    assert_equal "true", keyboard_result["expanded"]
    assert keyboard_result["menuVisible"]
    assert_equal "b", keyboard_result["hiddenValue"]
  end

  test "lazy loader replays pre-connect focus on settings-search and details toggle on reports-section" do
    # 1. Pre-connect focus on settings-search triggers load() once registered
    visit root_path
    focus_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("settings-search")) {
        done({ skipped: true });
        return;
      }

      const originalFetch = window.fetch;
      let indexFetchCalls = 0;
      window.fetch = (...args) => {
        if (String(args[0]).includes("/settings/test-lazy-page")) {
          indexFetchCalls += 1;
          return Promise.resolve(new Response("<main><h2>Two-Factor Auth</h2></main>", { status: 200 }));
        }
        return originalFetch.apply(window, args);
      };

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "settings-search");
      wrapper.setAttribute("data-settings-search-scope-value", "lazy-test");
      wrapper.setAttribute("data-settings-search-pages-value", JSON.stringify([{ path: "/settings/test-lazy-page", label: "Security" }]));
      wrapper.innerHTML = `
        <input type="search"
               data-settings-search-target="input"
               data-action="input->settings-search#filter keydown->settings-search#keydown focus->settings-search#load">
        <div data-settings-search-target="nav"></div>
        <div class="hidden" data-settings-search-target="results"><ul></ul></div>
        <div class="hidden" data-settings-search-target="empty"></div>
        <template data-settings-search-target="template">
          <li><a><span data-slot="icon"></span><span data-slot="title"></span><span data-slot="subtitle"></span></a></li>
        </template>
      `;
      document.body.appendChild(wrapper);

      const input = wrapper.querySelector("input");
      input.dispatchEvent(new FocusEvent("focus", { bubbles: false }));

      const deadline = Date.now() + 3500;
      const poll = () => {
        if (window.Stimulus.router.modulesByIdentifier.has("settings-search") && indexFetchCalls > 0) {
          window.fetch = originalFetch;
          done({ skipped: false, registered: true, indexFetchCalls });
        } else if (Date.now() > deadline) {
          window.fetch = originalFetch;
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("settings-search"),
            indexFetchCalls
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not focus_result["skipped"], "Expected settings-search to start unloaded on root_path"
    assert focus_result["registered"]
    assert_equal 1, focus_result["indexFetchCalls"], "Expected buffered focus to replay settings-search#load"

    # 2. Pre-connect <details> toggle on reports-section persists preference via save()
    visit root_path
    toggle_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("reports-section")) {
        done({ skipped: true });
        return;
      }

      let injectedCsrfMeta = null;
      if (!document.querySelector('meta[name="csrf-token"]')) {
        injectedCsrfMeta = document.createElement("meta");
        injectedCsrfMeta.name = "csrf-token";
        injectedCsrfMeta.content = "test-csrf-token";
        document.head.appendChild(injectedCsrfMeta);
      }

      const originalFetch = window.fetch;
      let savedBody = null;
      window.fetch = (...args) => {
        if (String(args[0]).includes("/reports/update_preferences")) {
          savedBody = args[1]?.body || null;
          return Promise.resolve(new Response("{}", { status: 200 }));
        }
        return originalFetch.apply(window, args);
      };

      const cleanup = () => {
        window.fetch = originalFetch;
        if (injectedCsrfMeta) injectedCsrfMeta.remove();
      };

      const section = document.createElement("section");
      section.setAttribute("data-controller", "reports-section");
      section.setAttribute("data-reports-section-section-key-value", "cash_flow");
      section.setAttribute("data-reports-section-collapsed-value", "false");
      section.innerHTML = `
        <details open data-reports-section-target="details" data-action="toggle->reports-section#save">
          <summary>Cash Flow</summary>
          <div>Chart</div>
        </details>
      `;
      document.body.appendChild(section);

      const details = section.querySelector("details");
      details.open = false;
      details.dispatchEvent(new Event("toggle", { bubbles: false }));

      const deadline = Date.now() + 3500;
      const poll = () => {
        if (window.Stimulus.router.modulesByIdentifier.has("reports-section") && savedBody) {
          cleanup();
          done({ skipped: false, registered: true, savedBody });
        } else if (Date.now() > deadline) {
          cleanup();
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("reports-section"),
            savedBody
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not toggle_result["skipped"], "Expected reports-section to start unloaded on root_path"
    assert toggle_result["registered"]
    assert_includes toggle_result["savedBody"].to_s, '"cash_flow":true'

    # 3. Pre-connect <details> collapse on rules-filter survives connect() restoring stale localStorage
    visit root_path
    rules_toggle_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("rules-filter")) {
        done({ skipped: true });
        return;
      }

      const storageKey = "rule-group-collapsed:lazy-test-group";
      localStorage.removeItem(storageKey);

      const root = document.createElement("div");
      root.setAttribute("data-controller", "rules-filter");
      root.innerHTML = `
        <input type="text" value="" data-rules-filter-target="input">
        <div class="hidden" data-rules-filter-target="empty"></div>
        <div class="hidden" data-rules-filter-target="dragHint"></div>
        <button type="button" class="hidden" data-rules-filter-target="reset"></button>
        <div class="hidden" data-rules-filter-target="badges"></div>
        <div data-rules-filter-target="group" data-group-id="lazy-test-group">
          <details open data-rules-filter-target="disclosure" data-action="toggle->rules-filter#groupToggled">
            <summary>Rule Group</summary>
            <div>Rules</div>
          </details>
        </div>
      `;
      document.body.appendChild(root);

      const details = root.querySelector("details");
      details.open = false;
      details.dispatchEvent(new Event("toggle", { bubbles: false }));

      const deadline = Date.now() + 3500;
      const poll = () => {
        if (window.Stimulus.router.modulesByIdentifier.has("rules-filter")) {
          setTimeout(() => {
            const stored = localStorage.getItem(storageKey);
            localStorage.removeItem(storageKey);
            done({
              skipped: false,
              registered: true,
              detailsOpen: details.open,
              stored
            });
          }, 150);
        } else if (Date.now() > deadline) {
          const stored = localStorage.getItem(storageKey);
          localStorage.removeItem(storageKey);
          done({
            skipped: false,
            registered: false,
            detailsOpen: details.open,
            stored
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not rules_toggle_result["skipped"], "Expected rules-filter to start unloaded on root_path"
    assert rules_toggle_result["registered"]
    assert_equal false, rules_toggle_result["detailsOpen"], "Expected pre-connect <details> collapse not to be reverted by connect()"
    assert_equal "true", rules_toggle_result["stored"], "Expected rules-filter#groupToggled to persist collapsed state"
  end

  test "lazy loader replays initial click and ArrowDown keydown on DS::TagSelect once tag-select registers" do
    # 1. Non-submit button click before tag-select registers
    visit root_path
    click_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("tag-select")) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "tag-select");
      wrapper.setAttribute("data-action", "keydown->tag-select#handleKeydown");
      wrapper.innerHTML = `
        <button type="button" data-tag-select-target="button" data-action="click->tag-select#toggle" aria-expanded="false">
          <span data-tag-select-target="selectionContainer" data-placeholder="None">
            <span class="text-secondary" data-test-placeholder>None</span>
          </span>
        </button>
        <div data-tag-select-hidden-inputs></div>
        <div class="hidden" data-tag-select-target="menu">
          <input type="search" data-tag-select-target="search">
          <div role="option" data-tag-select-target="option" data-tag-id="1" data-tag-name="Work" aria-selected="false">Work</div>
        </div>
      `;
      document.body.appendChild(wrapper);

      const innerPlaceholder = wrapper.querySelector("[data-test-placeholder]");
      innerPlaceholder.click();

      const deadline = Date.now() + 3500;
      const poll = () => {
        const button = wrapper.querySelector("[data-tag-select-target='button']");
        const menu = wrapper.querySelector("[data-tag-select-target='menu']");
        if (
          window.Stimulus.router.modulesByIdentifier.has("tag-select") &&
          button.getAttribute("aria-expanded") === "true" &&
          !menu.classList.contains("hidden")
        ) {
          done({
            skipped: false,
            registered: true,
            placeholderDetached: !innerPlaceholder.isConnected,
            expanded: button.getAttribute("aria-expanded"),
            menuVisible: true
          });
        } else if (Date.now() > deadline) {
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("tag-select"),
            placeholderDetached: !innerPlaceholder.isConnected,
            expanded: button.getAttribute("aria-expanded"),
            menuVisible: !menu.classList.contains("hidden")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not click_result["skipped"], "Expected tag-select to start unloaded on root_path"
    assert click_result["registered"]
    assert click_result["placeholderDetached"], "Expected connect() to detach the clicked inner placeholder span"
    assert_equal "true", click_result["expanded"]
    assert click_result["menuVisible"]

    # 2. ArrowDown keydown before tag-select registers
    visit root_path
    key_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("tag-select")) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "tag-select");
      wrapper.setAttribute("data-action", "keydown->tag-select#handleKeydown");
      wrapper.innerHTML = `
        <button type="button" data-tag-select-target="button" data-action="click->tag-select#toggle" aria-expanded="false">
          <span data-tag-select-target="selectionContainer" data-placeholder="None">None</span>
        </button>
        <div data-tag-select-hidden-inputs></div>
        <div class="hidden" data-tag-select-target="menu">
          <input type="search" data-tag-select-target="search">
          <div role="option" data-tag-select-target="option" data-tag-id="1" data-tag-name="Work" aria-selected="false">Work</div>
        </div>
      `;
      document.body.appendChild(wrapper);

      const button = wrapper.querySelector("[data-tag-select-target='button']");
      button.focus();
      const keyEvent = new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true });
      button.dispatchEvent(keyEvent);

      const deadline = Date.now() + 5000;
      const poll = () => {
        const menu = wrapper.querySelector("[data-tag-select-target='menu']");
        if (
          window.Stimulus.router.modulesByIdentifier.has("tag-select") &&
          button.getAttribute("aria-expanded") === "true" &&
          !menu.classList.contains("hidden")
        ) {
          done({
            skipped: false,
            registered: true,
            scrollPrevented: keyEvent.defaultPrevented,
            expanded: button.getAttribute("aria-expanded"),
            menuVisible: true
          });
        } else if (Date.now() > deadline) {
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("tag-select"),
            scrollPrevented: keyEvent.defaultPrevented,
            expanded: button.getAttribute("aria-expanded"),
            menuVisible: !menu.classList.contains("hidden")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not key_result["skipped"], "Expected tag-select to start unloaded on root_path"
    assert key_result["registered"]
    assert key_result["scrollPrevented"]
    assert_equal "true", key_result["expanded"]
    assert key_result["menuVisible"]
  end

  test "lazy loader preserves Alt-click modifier on admin-invitation-delete submitter" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("admin-invitation-delete")) {
        done({ skipped: true });
        return;
      }

      const container = document.createElement("div");
      container.setAttribute("data-controller", "admin-invitation-delete");
      container.setAttribute("data-admin-invitation-delete-delete-all-label-value", "Deleting all...");
      container.innerHTML = `
        <form id="single-delete-form">
          <button type="submit"
                  data-admin-invitation-delete-target="button"
                  data-action="click->admin-invitation-delete#handleClick">Delete</button>
        </form>
        <form id="destroy-all-form" data-admin-invitation-delete-target="destroyAllForm"></form>
      `;

      const singleForm = container.querySelector("#single-delete-form");
      const destroyAllForm = container.querySelector("#destroy-all-form");
      let singleSubmits = 0;
      let destroyAllSubmits = 0;

      const onSubmit = (e) => {
        if (e.target === singleForm) {
          e.preventDefault();
          singleSubmits += 1;
        } else if (e.target === destroyAllForm) {
          e.preventDefault();
          destroyAllSubmits += 1;
          setTimeout(() => {
            document.removeEventListener("submit", onSubmit);
            done({
              skipped: false,
              registered: window.Stimulus.router.modulesByIdentifier.has("admin-invitation-delete"),
              singleSubmits,
              destroyAllSubmits,
              buttonText: container.querySelector("button").textContent
            });
          }, 50);
        }
      };
      document.addEventListener("submit", onSubmit);
      document.body.appendChild(container);

      const button = container.querySelector("button");
      button.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, button: 0, altKey: true }));

      setTimeout(() => {
        document.removeEventListener("submit", onSubmit);
        done({
          skipped: false,
          registered: window.Stimulus.router.modulesByIdentifier.has("admin-invitation-delete"),
          singleSubmits,
          destroyAllSubmits,
          buttonText: button.textContent
        });
      }, 5000);
    JS

    assert_not result["skipped"], "Expected admin-invitation-delete to start unloaded on root_path"
    assert result["registered"]
    assert_equal 0, result["singleSubmits"]
    assert_equal 1, result["destroyAllSubmits"]
    assert_equal "Deleting all...", result["buttonText"]
  end

  test "lazy loader does not double-fire click after prevented Enter keydown on native button" do
    visit transactions_categorize_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("dashboard-section")) {
        done({ skipped: true });
        return;
      }

      let injectedCsrfMeta = null;
      if (!document.querySelector('meta[name="csrf-token"]')) {
        injectedCsrfMeta = document.createElement("meta");
        injectedCsrfMeta.name = "csrf-token";
        injectedCsrfMeta.content = "test-csrf-token";
        document.head.appendChild(injectedCsrfMeta);
      }

      const originalFetch = window.fetch;
      let patchCalls = 0;
      window.fetch = (...args) => {
        if (String(args[0]).includes("/dashboard/preferences")) {
          patchCalls += 1;
          return Promise.resolve(new Response("{}", { status: 200 }));
        }
        return originalFetch.apply(window, args);
      };

      const cleanup = () => {
        window.fetch = originalFetch;
        if (injectedCsrfMeta) injectedCsrfMeta.remove();
      };

      const section = document.createElement("div");
      section.setAttribute("data-controller", "dashboard-section");
      section.setAttribute("data-dashboard-section-section-key-value", "net_worth");
      section.setAttribute("data-dashboard-section-collapsed-value", "false");
      section.innerHTML = `
        <button type="button"
                aria-expanded="true"
                data-dashboard-section-target="button"
                data-action="click->dashboard-section#toggle keydown->dashboard-section#handleToggleKeydown">
          Toggle
          <span data-dashboard-section-target="chevron"></span>
        </button>
        <div data-dashboard-section-target="content">Body</div>
      `;
      document.body.appendChild(section);

      const button = section.querySelector("button");
      button.focus();
      button.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
      button.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, button: 0 }));

      const deadline = Date.now() + 3500;
      const poll = () => {
        if (window.Stimulus.router.modulesByIdentifier.has("dashboard-section") && patchCalls > 0) {
          setTimeout(() => {
            cleanup();
            done({
              skipped: false,
              registered: true,
              patchCalls,
              expanded: button.getAttribute("aria-expanded"),
              contentHidden: section.querySelector("[data-dashboard-section-target='content']").classList.contains("hidden")
            });
          }, 100);
        } else if (Date.now() > deadline) {
          cleanup();
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("dashboard-section"),
            patchCalls,
            expanded: button.getAttribute("aria-expanded"),
            contentHidden: section.querySelector("[data-dashboard-section-target='content']").classList.contains("hidden")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected dashboard-section to start unloaded on transactions_categorize_path"
    assert result["registered"]
    assert_equal 1, result["patchCalls"], "Expected single toggle, not keydown + click double-fire"
    assert_equal "false", result["expanded"]
    assert result["contentHidden"]
  end

  test "lazy loader honors preventDefault from buffered keydown.enter inside form and respects keydown.escape filter" do
    # 1. keydown.enter->rules-filter#ignoreEnter prevents deferred form submission
    visit root_path
    enter_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("rules-filter")) {
        done({ skipped: true });
        return;
      }

      const form = document.createElement("form");
      form.setAttribute("data-controller", "rules-filter");
      form.innerHTML = `
        <input type="text" name="q" value="coffee" data-rules-filter-target="input" data-action="keydown.enter->rules-filter#ignoreEnter">
        <div class="hidden" data-rules-filter-target="empty"></div>
        <div class="hidden" data-rules-filter-target="dragHint"></div>
        <button type="button" class="hidden" data-rules-filter-target="reset"></button>
        <div class="hidden" data-rules-filter-target="badges"></div>
        <button type="submit">Search</button>
      `;

      let submitCount = 0;
      const onSubmit = (e) => {
        if (e.target !== form) return;
        e.preventDefault();
        submitCount += 1;
      };
      document.addEventListener("submit", onSubmit);
      document.body.appendChild(form);

      const input = form.querySelector("input");
      input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
      form.dispatchEvent(new SubmitEvent("submit", { bubbles: true, cancelable: true }));

      const deadline = Date.now() + 5000;
      const poll = () => {
        if (window.Stimulus.router.modulesByIdentifier.has("rules-filter")) {
          setTimeout(() => {
            document.removeEventListener("submit", onSubmit);
            done({ skipped: false, registered: true, submitCount });
          }, 150);
        } else if (Date.now() > deadline) {
          document.removeEventListener("submit", onSubmit);
          done({ skipped: false, registered: false, submitCount });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not enter_result["skipped"], "Expected rules-filter to start unloaded on root_path"
    assert enter_result["registered"]
    assert_equal 0, enter_result["submitCount"], "Expected prevented keydown.enter to suppress deferred submit"

    # 2. keydown.escape filter must NOT match unrelated keys like ArrowDown
    visit root_path
    escape_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("categorize")) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.innerHTML = `
        <div data-controller="categorize">
          <input type="text" data-action="keydown.escape->categorize#cancelFilterEdit">
        </div>
      `;
      // Attach after removing data-controller from an inactive clone? No, keep lazy target unloaded by
      // dispatching ArrowDown on an element whose action ONLY matches keydown.escape and ensuring no
      // premature scroll preventDefault or false filter match happens.
      const nonEditable = document.createElement("div");
      nonEditable.setAttribute("tabindex", "0");
      nonEditable.setAttribute("data-action", "keydown.escape->categorize#cancelFilterEdit");
      wrapper.firstElementChild.appendChild(nonEditable);
      document.body.appendChild(wrapper);

      const arrowEvent = new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true });
      nonEditable.dispatchEvent(arrowEvent);

      done({
        skipped: false,
        arrowPrevented: arrowEvent.defaultPrevented
      });
    JS

    assert_not escape_result["skipped"]
    assert_not escape_result["arrowPrevented"], "Expected keydown.escape filter not to match ArrowDown"
  end

  test "lazy loader replays pre-connect pagination per_page change via selectable-link" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("selectable-link")) {
        done({ skipped: true });
        return;
      }

      let visitedUrl = null;
      const onBeforeVisit = (e) => {
        e.preventDefault();
        visitedUrl = e.detail.url;
      };
      document.addEventListener("turbo:before-visit", onBeforeVisit);

      const select = document.createElement("select");
      select.name = "per_page";
      select.setAttribute("data-controller", "selectable-link");
      select.setAttribute("data-action", "change->selectable-link#handleChange");
      select.innerHTML = `<option value="10" selected>10</option><option value="50">50</option>`;
      document.body.appendChild(select);

      select.value = "50";
      select.dispatchEvent(new Event("change", { bubbles: true }));

      const deadline = Date.now() + 5000;
      const poll = () => {
        if (window.Stimulus.router.modulesByIdentifier.has("selectable-link") && visitedUrl) {
          document.removeEventListener("turbo:before-visit", onBeforeVisit);
          done({ skipped: false, registered: true, visitedUrl });
        } else if (Date.now() > deadline) {
          document.removeEventListener("turbo:before-visit", onBeforeVisit);
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("selectable-link"),
            visitedUrl
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected selectable-link to start unloaded on root_path"
    assert result["registered"]
    assert_includes result["visitedUrl"].to_s, "per_page=50"
  end

  test "lazy loader replays submitter click action before submitting external form and honors preventDefault" do
    visit root_path

    # 1. Valid domain: submitter click copies live domain into external form before requestSubmit.
    valid_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("account-logo-picker")) {
        done({ skipped: true });
        return;
      }

      const container = document.createElement("div");
      container.innerHTML = `
        <form id="account-form-test">
          <input type="text" name="account[institution_domain]" value="chase.com">
          <input type="text" name="account[institution_name]" value="Chase">
          <div data-controller="account-logo-picker">
            <input type="hidden" data-account-logo-picker-target="choice">
            <button type="submit"
                    form="external-logo-options-form"
                    data-action="account-logo-picker#search"
                    data-account-logo-picker-target="pick">
              Pick icon
            </button>
            <p class="hidden" data-account-logo-picker-target="pickHint">Domain needed</p>
          </div>
        </form>
        <form id="external-logo-options-form">
          <input type="hidden" name="institution_domain" value="old.example">
          <input type="hidden" name="institution_name" value="Old">
        </form>
      `;

      const externalForm = container.querySelector("#external-logo-options-form");
      let submitCount = 0;
      const onSubmit = (e) => {
        if (e.target !== externalForm) return;
        e.preventDefault();
        document.removeEventListener("submit", onSubmit);
        submitCount += 1;
        done({
          skipped: false,
          submitCount,
          domain: externalForm.elements.namedItem("institution_domain").value,
          name: externalForm.elements.namedItem("institution_name").value,
          registered: window.Stimulus.router.modulesByIdentifier.has("account-logo-picker")
        });
      };
      document.addEventListener("submit", onSubmit);

      document.body.appendChild(container);
      container.querySelector("[data-account-logo-picker-target='pick']").click();
    JS

    assert_not valid_result["skipped"], "Expected account-logo-picker to start unloaded on root_path"
    assert valid_result["registered"]
    assert_equal 1, valid_result["submitCount"]
    assert_equal "chase.com", valid_result["domain"]
    assert_equal "Chase", valid_result["name"]

    # 2. Invalid domain on fresh page load: submitter click calls preventDefault and blocks submit.
    visit root_path
    invalid_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("account-logo-picker")) {
        done({ skipped: true });
        return;
      }

      const container = document.createElement("div");
      container.innerHTML = `
        <form id="account-form-invalid">
          <input type="text" name="account[institution_domain]" value="not a domain">
          <div data-controller="account-logo-picker">
            <input type="hidden" data-account-logo-picker-target="choice">
            <button type="submit"
                    form="external-logo-options-invalid"
                    data-action="account-logo-picker#search"
                    data-account-logo-picker-target="pick">
              Pick icon
            </button>
            <p class="hidden" data-account-logo-picker-target="pickHint">Domain needed</p>
          </div>
        </form>
        <form id="external-logo-options-invalid">
          <input type="hidden" name="institution_domain" value="">
        </form>
      `;

      const externalForm = container.querySelector("#external-logo-options-invalid");
      let submitCount = 0;
      const onSubmit = (e) => {
        if (e.target !== externalForm) return;
        e.preventDefault();
        submitCount += 1;
      };
      document.addEventListener("submit", onSubmit);

      document.body.appendChild(container);
      container.querySelector("[data-account-logo-picker-target='pick']").click();

      const deadline = Date.now() + 5000;
      const poll = () => {
        const hint = container.querySelector("[data-account-logo-picker-target='pickHint']");
        if (
          window.Stimulus.router.modulesByIdentifier.has("account-logo-picker") &&
          !hint.classList.contains("hidden")
        ) {
          setTimeout(() => {
            document.removeEventListener("submit", onSubmit);
            done({
              skipped: false,
              submitCount,
              hintVisible: !hint.classList.contains("hidden"),
              registered: true
            });
          }, 100);
        } else if (Date.now() > deadline) {
          document.removeEventListener("submit", onSubmit);
          done({
            skipped: false,
            submitCount,
            hintVisible: !hint.classList.contains("hidden"),
            registered: window.Stimulus.router.modulesByIdentifier.has("account-logo-picker")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not invalid_result["skipped"], "Expected account-logo-picker to start unloaded on root_path"
    assert invalid_result["registered"]
    assert invalid_result["hintVisible"]
    assert_equal 0, invalid_result["submitCount"]
  end
  test "lazy loader preserves form values on unmodified transaction-type-tabs anchor click and allows modified clicks" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("transaction-type-tabs")) {
        done({ skipped: true });
        return;
      }

      const form = document.createElement("form");
      form.innerHTML = `
        <section data-controller="transaction-type-tabs">
          <a href="/transactions/new?nature=outflow"
             data-turbo-frame="modal"
             data-action="click->transaction-type-tabs#selectTab"
             data-nature="outflow"
             data-transaction-type-tabs-target="tab"
             aria-current="true">
            <span>Expense</span>
          </a>
          <a href="/transactions/new?nature=inflow"
             data-turbo-frame="modal"
             data-action="click->transaction-type-tabs#selectTab"
             data-nature="inflow"
             data-transaction-type-tabs-target="tab">
            <span data-test-income-label>Income</span>
          </a>
          <input type="hidden" name="entry[nature]" value="outflow" data-transaction-type-tabs-target="natureField">
        </section>
        <input type="text" name="entry[name]" value="Paycheck">
        <input type="text" name="entry[amount]" value="2500">
      `;
      document.body.appendChild(form);

      let visitCount = 0;
      const onBeforeVisit = (e) => {
        visitCount += 1;
        e.preventDefault();
      };
      document.addEventListener("turbo:before-visit", onBeforeVisit);

      const incomeLink = form.querySelector('[data-nature="inflow"]');
      const modifiedEvent = new MouseEvent("click", {
        bubbles: true,
        cancelable: true,
        button: 0,
        metaKey: true
      });
      const suppressNativeNav = (e) => {
        if (e.metaKey) e.preventDefault();
      };
      incomeLink.addEventListener("click", suppressNativeNav);
      let modifiedPreventedByLoader = false;
      const checkModifiedBeforeBubble = (e) => {
        if (e.metaKey) modifiedPreventedByLoader = e.defaultPrevented;
      };
      incomeLink.addEventListener("click", checkModifiedBeforeBubble, { capture: true });
      incomeLink.dispatchEvent(modifiedEvent);
      incomeLink.removeEventListener("click", checkModifiedBeforeBubble, { capture: true });
      incomeLink.removeEventListener("click", suppressNativeNav);

      // Now perform an unmodified click on the inner <span> before transaction-type-tabs connects.
      form.querySelector("[data-test-income-label]").click();

      const deadline = Date.now() + 3500;
      const poll = () => {
        const natureField = form.querySelector('[data-transaction-type-tabs-target="natureField"]');
        if (
          window.Stimulus.router.modulesByIdentifier.has("transaction-type-tabs") &&
          natureField.value === "inflow"
        ) {
          document.removeEventListener("turbo:before-visit", onBeforeVisit);
          done({
            skipped: false,
            registered: true,
            modifiedPreventedByLoader,
            visitCount,
            nature: natureField.value,
            nameValue: form.querySelector('input[name="entry[name]"]').value,
            amountValue: form.querySelector('input[name="entry[amount]"]').value
          });
        } else if (Date.now() > deadline) {
          document.removeEventListener("turbo:before-visit", onBeforeVisit);
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("transaction-type-tabs"),
            modifiedPreventedByLoader,
            visitCount,
            nature: natureField.value,
            nameValue: form.querySelector('input[name="entry[name]"]').value,
            amountValue: form.querySelector('input[name="entry[amount]"]').value
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected transaction-type-tabs to start unloaded on root_path"
    assert result["registered"]
    assert_not result["modifiedPreventedByLoader"], "Expected Cmd/Meta-click on anchor to bypass lazy click interception"
    assert_equal 0, result["visitCount"], "Expected unmodified click to update hidden nature without Turbo navigation"
    assert_equal "inflow", result["nature"]
    assert_equal "Paycheck", result["nameValue"]
    assert_equal "2500", result["amountValue"]

    # Also verify data-turbo-method / data-turbo-confirm / data-turbo-stream anchors bypass
    # interception, and that an in-form anchor falling back to navigation cancels a racing submit.
    visit root_path
    fallback_result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      const realImportmap = document.querySelector("script[type=importmap]");
      const parsed = JSON.parse(realImportmap.textContent || "{}");
      const fakeImportmap = document.createElement("script");
      fakeImportmap.type = "importmap";
      fakeImportmap.textContent = JSON.stringify({
        imports: {
          ...(parsed.imports || {}),
          "controllers/missing_tabs_controller": "/nonexistent/missing_tabs_controller.js"
        }
      });
      document.head.prepend(fakeImportmap);

      const form = document.createElement("form");
      form.innerHTML = `
        <section data-controller="missing-tabs">
          <a href="/transactions/new?nature=inflow"
             data-turbo-frame="modal"
             data-action="click->missing-tabs#selectTab">Income</a>
          <a href="/items/1"
             data-turbo-method="delete"
             data-turbo-confirm="Delete?"
             data-action="click->missing-tabs#selectTab">Delete</a>
          <input type="hidden" name="entry[nature]" value="outflow">
        </section>
        <button type="submit">Save</button>
      `;
      document.body.appendChild(form);

      // 1. data-turbo-method/confirm anchor must NOT be intercepted by lazy loader.
      const deleteLink = form.querySelector('[data-turbo-method="delete"]');
      let deletePreventedByLoader = false;
      const checkDelete = (e) => {
        deletePreventedByLoader = e.defaultPrevented;
        e.preventDefault();
        e.stopImmediatePropagation();
      };
      deleteLink.addEventListener("click", checkDelete, { capture: true });
      deleteLink.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, button: 0 }));
      deleteLink.removeEventListener("click", checkDelete, { capture: true });

      // 2. Unmodified click on failing in-form anchor followed immediately by submit:
      //    fallback Turbo.visit should fire and cancel the racing form submit.
      let fallbackVisitUrl = null;
      const onBeforeVisit = (e) => {
        fallbackVisitUrl = String(e.detail?.url || "visited");
        e.preventDefault();
      };
      const onBeforeFetch = (e) => {
        const url = String(e.detail?.url || "");
        if (!url.includes("/transactions/new?nature=inflow")) return;
        fallbackVisitUrl = url;
        e.preventDefault();
      };
      document.addEventListener("turbo:before-visit", onBeforeVisit);
      document.addEventListener("turbo:before-fetch-request", onBeforeFetch);

      let submitCount = 0;
      const onSubmit = (e) => {
        if (e.target !== form) return;
        e.preventDefault();
        submitCount += 1;
      };
      document.addEventListener("submit", onSubmit);

      form.querySelector('[data-turbo-frame="modal"]').click();
      form.requestSubmit();

      const deadline = Date.now() + 3500;
      const poll = () => {
        if (fallbackVisitUrl !== null || Date.now() > deadline) {
          setTimeout(() => {
            document.removeEventListener("turbo:before-visit", onBeforeVisit);
            document.removeEventListener("turbo:before-fetch-request", onBeforeFetch);
            document.removeEventListener("submit", onSubmit);
            fakeImportmap.remove();
            done({ deletePreventedByLoader, fallbackVisitUrl, submitCount });
          }, 100);
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not fallback_result["deletePreventedByLoader"], "Expected data-turbo-method/confirm link to bypass lazy interception"
    assert_includes fallback_result["fallbackVisitUrl"].to_s, "/transactions/new?nature=inflow"
    assert_equal 0, fallback_result["submitCount"], "Expected fallback anchor navigation to cancel racing stale form submit"
  end

  test "categorize disables select during in-flight assignEntry PATCH and re-enables on error" do
    @user.family.accounts.each { |a| a.entries.delete_all }
    entry = create_transaction(account: accounts(:depository), name: "Roastery Coffee")
    category = categories(:food_and_drink)

    visit transactions_categorize_path
    assert_selector "select[name='category_id'][data-entry-id='#{entry.id}']"

    result = page.evaluate_async_script(<<~JS, entry.id, category.id)
      const [entryId, categoryId, done] = arguments;
      const select = document.querySelector(`select[name='category_id'][data-entry-id='${entryId}']`);
      const originalFetch = window.fetch.bind(window);
      let resolveFetch;
      let patchCalls = 0;

      window.fetch = (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        if (init?.method === "PATCH" && url.includes("assign_entry")) {
          patchCalls += 1;
          return new Promise((resolve) => {
            resolveFetch = resolve;
          });
        }
        return originalFetch(input, init);
      };

      select.value = categoryId;
      select.dispatchEvent(new Event("change", { bubbles: true }));

      const disabledDuringRequest = select.disabled;
      resolveFetch(new Response("Server error", { status: 500, statusText: "Internal Server Error" }));

      const deadline = Date.now() + 3500;
      const poll = () => {
        if (!select.disabled && select.value === "") {
          window.fetch = originalFetch;
          done({
            patchCalls,
            disabledDuringRequest,
            disabledAfterError: select.disabled,
            valueAfterError: select.value
          });
        } else if (Date.now() > deadline) {
          window.fetch = originalFetch;
          done({
            patchCalls,
            disabledDuringRequest,
            disabledAfterError: select.disabled,
            valueAfterError: select.value
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_equal 1, result["patchCalls"]
    assert result["disabledDuringRequest"], "Expected select to be disabled while assignEntry PATCH is in flight"
    assert_not result["disabledAfterError"], "Expected select to re-enable after PATCH failure"
    assert_equal "", result["valueAfterError"]
  end

  test "lazy loader does not block form submission for failing cosmetic controllers and shows recoverable error for failing required submit controllers" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];

      // Prepend a temporary importmap entry pointing to unresolvable specifiers so
      // canLoadController() sees them as lazy candidates and import() rejects cleanly.
      const realImportmap = document.querySelector("script[type=importmap]");
      const parsed = JSON.parse(realImportmap.textContent || "{}");
      const fakeImportmap = document.createElement("script");
      fakeImportmap.type = "importmap";
      fakeImportmap.textContent = JSON.stringify({
        imports: {
          ...(parsed.imports || {}),
          "controllers/missing_cosmetic_controller": "/nonexistent/missing_cosmetic_controller.js",
          "controllers/missing_required_controller": "/nonexistent/missing_required_controller.js"
        }
      });
      document.head.prepend(fakeImportmap);

      const cleanup = () => fakeImportmap.remove();

      // 1. Form with a failing cosmetic controller (no submit/formdata action) still submits.
      const cosmeticForm = document.createElement("form");
      cosmeticForm.setAttribute("data-controller", "missing-cosmetic");
      cosmeticForm.innerHTML = `<input type="text" name="name" value="Lunch"><button type="submit">Save</button>`;
      let cosmeticSubmits = 0;
      const onCosmeticSubmit = (e) => {
        if (e.target !== cosmeticForm) return;
        e.preventDefault();
        cosmeticSubmits += 1;
      };
      document.addEventListener("submit", onCosmeticSubmit);
      document.body.appendChild(cosmeticForm);
      cosmeticForm.requestSubmit();
      document.removeEventListener("submit", onCosmeticSubmit);

      // 2. Form with a failing required submit controller surfaces a recoverable error
      //    and allows retry once the required action is no longer failing.
      const requiredForm = document.createElement("form");
      requiredForm.setAttribute("data-controller", "missing-required");
      requiredForm.setAttribute("data-action", "submit->missing-required#validate");
      requiredForm.innerHTML = `<button type="submit">Save</button>`;
      let requiredSubmits = 0;
      const onRequiredSubmit = (e) => {
        if (e.target !== requiredForm) return;
        e.preventDefault();
        requiredSubmits += 1;
      };
      document.addEventListener("submit", onRequiredSubmit);
      document.body.appendChild(requiredForm);
      requiredForm.requestSubmit();

      const deadline = Date.now() + 3500;
      const poll = () => {
        const alertEl = requiredForm.querySelector('[data-lazy-load-error][role="alert"]');
        if (alertEl) {
          const errorText = alertEl.textContent;
          // Simulate recovery (e.g. controller becomes registered) and verify retry works
          // and clears the error banner.
          requiredForm.removeAttribute("data-action");
          requiredForm.requestSubmit();
          const alertAfterRetry = requiredForm.querySelector('[data-lazy-load-error]');
          document.removeEventListener("submit", onRequiredSubmit);
          cleanup();
          done({
            cosmeticSubmits,
            cosmeticErrorPresent: Boolean(cosmeticForm.querySelector("[data-lazy-load-error]")),
            requiredSubmitsAfterFailure: requiredSubmits - 1,
            requiredSubmitsAfterRetry: requiredSubmits,
            errorText,
            alertClearedOnRetry: alertAfterRetry === null
          });
        } else if (Date.now() > deadline) {
          document.removeEventListener("submit", onRequiredSubmit);
          cleanup();
          done({
            cosmeticSubmits,
            cosmeticErrorPresent: Boolean(cosmeticForm.querySelector("[data-lazy-load-error]")),
            requiredSubmitsAfterFailure: requiredSubmits,
            requiredSubmitsAfterRetry: requiredSubmits,
            errorText: null,
            alertClearedOnRetry: false
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_equal 1, result["cosmeticSubmits"], "Expected form with failing cosmetic controller to submit immediately"
    assert_not result["cosmeticErrorPresent"]
    assert_equal 0, result["requiredSubmitsAfterFailure"], "Expected failing required submit controller not to submit silently"
    assert_includes result["errorText"].to_s, "try again"
    assert_equal 1, result["requiredSubmitsAfterRetry"], "Expected form retry to succeed after recovery"
    assert result["alertClearedOnRetry"], "Expected error banner to clear on successful retry"
  end

  test "lazy loader preserves explicit requestSubmit from replayed chat Enter keydown" do
    visit settings_profile_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (
        window.Stimulus.router.modulesByIdentifier.has("chat") ||
        window.Stimulus.router.modulesByIdentifier.has("chat-reservation")
      ) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "chat");
      wrapper.innerHTML = `
        <div data-controller="chat-reservation" data-chat-reservation-url-value="/chat_reservation">
          <div class="chat-reservation" role="status"></div>
          <form data-chat-target="form" data-action="submit->chat-reservation#hide">
            <textarea data-chat-target="input"
                      data-action="input->chat#autoResize keydown->chat#handleInputKeyDown">Hello Sure</textarea>
            <button type="submit" data-chat-target="submit">Send</button>
          </form>
        </div>
      `;

      const form = wrapper.querySelector("form");
      let submitCount = 0;
      const onSubmit = (e) => {
        if (e.target !== form) return;
        e.preventDefault();
        submitCount += 1;
      };
      document.addEventListener("submit", onSubmit);
      document.body.appendChild(wrapper);

      const textarea = wrapper.querySelector("textarea");
      textarea.dispatchEvent(
        new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true })
      );

      const deadline = Date.now() + 3500;
      const poll = () => {
        if (
          window.Stimulus.router.modulesByIdentifier.has("chat") &&
          window.Stimulus.router.modulesByIdentifier.has("chat-reservation") &&
          submitCount === 1
        ) {
          document.removeEventListener("submit", onSubmit);
          done({
            skipped: false,
            chatRegistered: true,
            reservationRegistered: true,
            submitCount
          });
        } else if (Date.now() > deadline) {
          document.removeEventListener("submit", onSubmit);
          done({
            skipped: false,
            chatRegistered: window.Stimulus.router.modulesByIdentifier.has("chat"),
            reservationRegistered: window.Stimulus.router.modulesByIdentifier.has("chat-reservation"),
            submitCount
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected chat and chat-reservation to start unloaded on settings_profile_path"
    assert result["chatRegistered"]
    assert result["reservationRegistered"]
    assert_equal 1, result["submitCount"], "Expected chat#handleInputKeyDown requestSubmit() not to be suppressed"
  end

  test "lazy loader preserves pre-connect row checkbox selection when bulk-select connects" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("bulk-select")) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "bulk-select");
      wrapper.setAttribute("data-bulk-select-singular-label-value", "transaction");
      wrapper.setAttribute("data-bulk-select-plural-label-value", "transactions");
      wrapper.innerHTML = `
        <div class="hidden" data-bulk-select-target="selectionBar">
          <input type="checkbox">
          <span data-bulk-select-target="selectionBarText"></span>
        </div>
        <input type="checkbox"
               data-id="txn-101"
               data-entry-type="Transaction"
               data-bulk-select-target="row"
               data-action="bulk-select#toggleRowSelection">
        <input type="checkbox"
               data-id="txn-102"
               data-entry-type="Transaction"
               data-bulk-select-target="row"
               data-action="bulk-select#toggleRowSelection">
      `;
      document.body.appendChild(wrapper);

      const firstCheckbox = wrapper.querySelector('[data-id="txn-101"]');
      const secondCheckbox = wrapper.querySelector('[data-id="txn-102"]');
      firstCheckbox.click();
      secondCheckbox.click();

      const deadline = Date.now() + 3500;
      const poll = () => {
        const controller = window.Stimulus.getControllerForElementAndIdentifier(wrapper, "bulk-select");
        if (controller && controller.selectedIdsValue.length === 2) {
          done({
            skipped: false,
            registered: true,
            firstChecked: firstCheckbox.checked,
            secondChecked: secondCheckbox.checked,
            selectedIds: controller.selectedIdsValue,
            barHidden: wrapper.querySelector('[data-bulk-select-target="selectionBar"]').classList.contains("hidden")
          });
        } else if (Date.now() > deadline) {
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("bulk-select"),
            firstChecked: firstCheckbox.checked,
            secondChecked: secondCheckbox.checked,
            selectedIds: controller ? controller.selectedIdsValue : [],
            barHidden: wrapper.querySelector('[data-bulk-select-target="selectionBar"]').classList.contains("hidden")
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected bulk-select to start unloaded on root_path"
    assert result["registered"]
    assert result["firstChecked"], "Expected first pre-connect checked row to stay checked"
    assert result["secondChecked"], "Expected second pre-connect checked row to stay checked"
    assert_equal %w[txn-101 txn-102], result["selectedIds"]
    assert_not result["barHidden"], "Expected bulk selection bar to be visible"
  end

  test "lazy loader replays discrete pre-connect clicks in order for split-transaction addRow" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      if (window.Stimulus.router.modulesByIdentifier.has("split-transaction")) {
        done({ skipped: true });
        return;
      }

      const wrapper = document.createElement("div");
      wrapper.setAttribute("data-controller", "split-transaction");
      wrapper.setAttribute("data-split-transaction-total-value", "100");
      wrapper.setAttribute("data-split-transaction-currency-value", "USD");
      wrapper.innerHTML = `
        <div data-split-transaction-target="remainingContainer">
          <span data-split-transaction-target="remaining">0.00</span>
        </div>
        <div class="hidden" data-split-transaction-target="error"></div>
        <div data-split-transaction-target="rowsContainer">
          <div data-split-transaction-target="row">
            <input type="number" value="100" data-split-transaction-target="amountInput">
          </div>
        </div>
        <template data-split-transaction-target="rowTemplate">
          <div data-split-transaction-target="row" data-row-idx="ROW_IDX_PLACEHOLDER">
            <input type="number" value="0" data-split-transaction-target="amountInput">
          </div>
        </template>
        <button type="button" data-action="click->split-transaction#addRow">Add split</button>
        <button type="submit" data-split-transaction-target="submitButton">Save</button>
      `;
      document.body.appendChild(wrapper);

      const addButton = wrapper.querySelector('button[data-action="click->split-transaction#addRow"]');
      addButton.click();
      addButton.click();

      const deadline = Date.now() + 3500;
      const poll = () => {
        const rows = wrapper.querySelectorAll('[data-split-transaction-target="row"]');
        if (
          window.Stimulus.router.modulesByIdentifier.has("split-transaction") &&
          rows.length === 3
        ) {
          done({ skipped: false, registered: true, rowCount: rows.length });
        } else if (Date.now() > deadline) {
          done({
            skipped: false,
            registered: window.Stimulus.router.modulesByIdentifier.has("split-transaction"),
            rowCount: rows.length
          });
        } else {
          setTimeout(poll, 25);
        }
      };
      poll();
    JS

    assert_not result["skipped"], "Expected split-transaction to start unloaded on root_path"
    assert result["registered"]
    assert_equal 3, result["rowCount"], "Expected two pre-connect Add split clicks to append two rows"
  end
end
