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

    page.execute_script(<<~JS)
      const toggle = document.getElementById("auto_fill");
      const form = toggle.closest("form");
      form.querySelector("button[type='submit'][data-budget-form-target='submit']").disabled = true;
      toggle.checked = true;
      form.setAttribute("data-controller", "budget-form");
    JS

    assert_selector "button[type='submit'][data-budget-form-target='submit']:not([disabled])"
    assert_equal format("%.2f", budget.estimated_income), find("#budget_expected_income").value
    assert_equal format("%.2f", budget.estimated_spending), find("#budget_budgeted_spending").value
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
end
