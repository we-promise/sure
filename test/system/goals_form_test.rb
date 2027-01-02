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
    @user.update!(locale: "en", preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  test "the required asterisk survives the label swap" do
    visit new_goal_path

    # A one-off can go without a target, so its marker is hidden, not removed:
    # `refresh()` runs on connect, and a swap that replaced the label's children
    # would leave nothing to show once a reserve is picked.
    label = find(".form-field__label", text: I18n.t("goals.form.fields.target_amount"))
    assert label.has_no_css?("span", text: "*"), "an optional target is marked as required"

    choose I18n.t("goals.form.kinds.maintained.label")

    swapped = find(".form-field__label", text: I18n.t("goals.form.fields.target_balance"))
    assert swapped.has_css?("span", text: "*"),
           "the label swap deleted the required marker"
  end

  test "a goal filled by a tag shows what the tag holds and saves without an amount" do
    account = Account.create!(family: @user.family, owner: @user, accountable: Depository.new, name: "Tag pot", currency: "USD", balance: 900)
    tag = @user.family.tags.create!(name: "Holiday fund")
    account.entries.create!(name: "Side job", date: Date.current, amount: -250, currency: "USD", entryable: Transaction.new(tags: [ tag ]))
    account.entries.create!(name: "Gift", date: 40.days.ago.to_date, amount: -80, currency: "GBP", entryable: Transaction.new(tags: [ tag ]))
    visit new_goal_path

    fill_in "goal[name]", with: "Holiday"
    check "goal_account_ids_#{account.id}"
    within("[data-tag-fills*='#{tag.id}']") do
      click_button I18n.t("goals.form.fields.fill_tag_none")
      find("[role='option']", text: "Holiday fund").click
    end

    assert_text "$250.00 so far"
    assert_text "Transactions in GBP aren't counted yet"
    assert_no_field "goal[allocations][#{account.id}]", disabled: :all

    click_on I18n.t("goals.form.create")

    assert_text I18n.t("goals.show.set_aside.heading")
    assert_text I18n.t("goals.show.funding_accounts.filled_by_tag", tag: "Holiday fund")
  end

  test "the pace hint reads naturally in Turkish with two accounts selected" do
    @user.update!(locale: "tr")
    visit new_goal_path

    fill_in "goal[target_amount]", with: "1200"
    find("[name='goal[target_date]']").set(1.year.from_now.to_date)
    all("[name='goal[account_ids][]']", minimum: 2).first(2).each(&:check)

    assert_selector "[data-goal-form-target='suggested']", text: "2 hesap üzerinden ayda"
  end
end
