require "application_system_test_case"

# The goal form swaps the amount field's label between "Target amount" and
# "Target balance" as the kind changes. The label also carries the
# required-field asterisk, in a span of its own, so how that swap is made
# decides whether the asterisk survives it — and only a browser can say.
class GoalsFormTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    # Goals sit behind the preview gate; without it the visit redirects to the
    # dashboard and the form never renders.
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  test "the required asterisk survives the label swap" do
    visit new_goal_path

    # This first check is the one that bites: `refresh()` runs on connect, so a
    # swap that replaced the label's children has already wiped the asterisk by
    # the time the page is idle — on every goal form, one-off included, with
    # nothing to put it back.
    label = find(".form-field__label", text: I18n.t("goals.form.fields.target_amount"))
    assert label.has_css?("span", text: "*"),
           "the required marker was gone before anything was even clicked"

    choose I18n.t("goals.form.kinds.maintained.label")

    swapped = find(".form-field__label", text: I18n.t("goals.form.fields.target_balance"))
    assert swapped.has_css?("span", text: "*"),
           "the label swap deleted the required marker"
  end

  # The minimum is checked against the amount the field submits. Typed with
  # more digits than a JS number keeps, "0.0049999999999999999999" reads as
  # about 0.005, which would round to 0.01, but it is sent as 0.00.
  test "a consumption below the minimum is blocked when submitted with Enter" do
    goal = goals(:vacation_italy)
    consumed = goal.consumed_amount
    visit consume_goal_path(goal)

    amount = find("input[name='amount']")
    amount.send_keys "0.0049999999999999999999", :enter

    assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount)
    assert_includes page.evaluate_script("arguments[0].validationMessage", amount), "0.01"
    assert_equal "0.0049999999999999999999", amount.value
    assert_equal consumed, goal.reload.consumed_amount
  end

  # The same in a euro goal, typed with the euro's comma.
  test "a comma consumption below the minimum is blocked when submitted with Enter" do
    goal = goals(:vacation_italy)
    goal.update_columns(currency: "EUR")
    consumed = goal.consumed_amount
    visit consume_goal_path(goal)

    amount = find("input[name='amount']")
    amount.send_keys "0,0049999999999999999999", :enter

    assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount)
    assert_equal "0,0049999999999999999999", amount.value
    assert_equal consumed, goal.reload.consumed_amount
  end

  # A decimal field checks its bound on the value it submits too: the
  # classifier threshold (min 0.05, two decimals) reads "0.0449999…" as
  # about 0.045, which would round to 0.05, but it is sent as 0.04.
  test "a decimal setting below its minimum is blocked when submitted with Enter" do
    visit settings_classifier_path
    threshold = find("input[name='bayes_settings[threshold]']")
    saved = @user.family.reload.bayes_settings_object.threshold

    threshold.fill_in with: ""
    threshold.send_keys "0.0449999999999999999999", :enter

    assert_equal false, page.evaluate_script("arguments[0].validity.valid", threshold)
    assert_includes page.evaluate_script("arguments[0].validationMessage", threshold), "0.05"
    assert_equal saved, @user.family.reload.bayes_settings_object.threshold
  end
end
