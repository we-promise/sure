require "application_system_test_case"

# Confirmation bodies interpolate names that come from bank feeds, providers and
# other family members, so the dialog has to show them as text.
class ConfirmDialogTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    login_as @user
  end

  test "shows a provider merchant's name as text instead of rendering it" do
    name = %(<img src=x onerror="document.body.dataset.injected='yes'"> Coffee)
    merchant = ProviderMerchant.create!(name: name, source: "plaid")
    Transaction.joins(entry: :account).merge(@user.accessible_accounts).first.update!(merchant: merchant)

    visit family_merchants_path

    within "tr", text: "Coffee" do
      find("[data-DS--menu-target='button']").click
    end
    click_on I18n.t("family_merchants.provider_merchant.remove")

    within "#confirm-dialog" do
      assert_text I18n.t("family_merchants.provider_merchant.remove_confirm_body", name: name)
      assert_no_selector "img"
    end
    assert_nil page.evaluate_script("document.body.dataset.injected")
  end

  test "eagerly connects confirm-dialog at boot for immediate Turbo confirm clicks" do
    visit root_path

    assert page.evaluate_script(<<~JS)
      Boolean(
        window.Stimulus &&
        window.Stimulus.getControllerForElementAndIdentifier(
          document.getElementById("confirm-dialog"),
          "confirm-dialog"
        )
      )
    JS

    page.execute_script(<<~JS)
      const form = document.createElement("form");
      form.id = "early-confirm-test-form";
      form.method = "post";
      form.action = "#";
      form.style.position = "fixed";
      form.style.top = "16px";
      form.style.left = "16px";
      form.style.zIndex = "9999";
      form.dataset.turboConfirm = JSON.stringify({
        title: "Immediate confirm",
        body: "Ready right after boot"
      });
      form.addEventListener("turbo:before-fetch-request", (event) => {
        event.preventDefault();
        document.body.dataset.earlyConfirmSubmitted = "yes";
      }, { once: true });
      const button = document.createElement("button");
      button.id = "early-confirm-test-button";
      button.type = "submit";
      button.textContent = "Run early confirm";
      form.appendChild(button);
      document.body.appendChild(form);
    JS

    click_button "Run early confirm"

    within "#confirm-dialog[open]" do
      assert_text "Immediate confirm"
      assert_text "Ready right after boot"
      find("button[value='confirm']").click
    end

    assert_no_selector "#confirm-dialog[open]"
    assert_selector "body[data-early-confirm-submitted='yes']"
  end

  test "falls back to window.confirm without throwing when confirm-dialog is not connected" do
    visit root_path

    result = page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      const origConfirm = window.confirm;
      const dialog = document.getElementById("confirm-dialog");
      const origControllerAttr = dialog.getAttribute("data-controller");
      const seenMessages = [];

      window.confirm = (message) => {
        seenMessages.push(message);
        return true;
      };

      const restore = () => {
        window.confirm = origConfirm;
        if (origControllerAttr !== null) {
          dialog.setAttribute("data-controller", origControllerAttr);
        }
      };

      // Simulate the pre-connection window where #confirm-dialog exists in the
      // DOM but its Stimulus controller is not connected yet.
      dialog.removeAttribute("data-controller");
      requestAnimationFrame(() => {
        try {
          Promise.all([
            Promise.resolve(
              Turbo.config.forms.confirm(
                JSON.stringify({ title: "Delete item?", body: "Cannot undo." })
              )
            ),
            Promise.resolve(Turbo.config.forms.confirm("Plain confirm"))
          ]).then(([jsonResult, plainResult]) => {
            restore();
            done({ jsonResult, plainResult, seenMessages, error: null });
          }).catch((err) => {
            restore();
            done({ jsonResult: null, plainResult: null, seenMessages, error: String(err) });
          });
        } catch (err) {
          restore();
          done({ jsonResult: null, plainResult: null, seenMessages, error: String(err) });
        }
      });
    JS

    assert_nil result["error"]
    assert_equal true, result["jsonResult"]
    assert_equal true, result["plainResult"]
    assert_equal [ "Delete item?\nCannot undo.", "Plain confirm" ], result["seenMessages"]
  end
end
