require "application_system_test_case"

class RefundsTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @purchase = create_transaction(account: accounts(:credit_card), name: "Zalando order", amount: 200, date: 10.days.ago.to_date)
    @refund = create_transaction(account: accounts(:depository), name: "Zalando return", amount: -80, date: 2.days.ago.to_date)
  end

  test "link a partial refund to its purchase from the drawer, then unlink it" do
    visit transactions_path
    click_on "Zalando return"

    within "turbo-frame#drawer" do
      find("summary", text: /#{I18n.t("transactions.show.settings")}/i).click
      click_on I18n.t("transactions.show.refund_link_button")
    end

    within "turbo-frame#modal dialog[open]" do
      find("input[name=q]").fill_in(with: "Zalando ord")
      within "#refund_purchases" do
        assert_text "Zalando order"
        click_on I18n.t("refunds.purchases.choose")
      end

      assert_text "Partly refunded"
      click_on I18n.t("refunds.confirm.submit")
    end

    assert_text I18n.t("refunds.create.success")
    assert_equal @purchase.transaction, @refund.transaction.reload.refund_as_inflow&.outflow_transaction

    click_on "Zalando order"
    within "turbo-frame#drawer" do
      assert_text "Refunded $80.00 of $200.00 · net cost $120.00"
      click_on I18n.t("transactions.refund.unlink")
    end
    within "#confirm-dialog" do
      click_on I18n.t("transactions.refund.unlink")
    end

    assert_text I18n.t("refunds.destroy.success")
    assert_nil @refund.transaction.reload.refund_as_inflow
  end

  test "spread one refund over several purchases without leaving the dialog" do
    big = create_transaction(account: accounts(:depository), name: "Store refund", amount: -300, date: 1.day.ago.to_date)
    small = create_transaction(account: accounts(:credit_card), name: "Order small", amount: 30, date: 5.days.ago.to_date)

    visit transactions_path
    click_on "Store refund"
    within "turbo-frame#drawer" do
      find("summary", text: /#{I18n.t("transactions.show.settings")}/i).click
      click_on I18n.t("transactions.show.refund_link_button")
    end

    within "turbo-frame#modal dialog[open]" do
      find("input[name=q]").fill_in(with: "Order small")
      within("#refund_purchases") { click_on I18n.t("refunds.purchases.choose") }
      click_on "Link $30.00"

      assert_text "Linked $30.00 to Order small. $270.00 of the refund is left"
      find("input[name=q]").fill_in(with: "Zalando ord")
      within("#refund_purchases") { click_on I18n.t("refunds.purchases.choose") }
      click_on "Link $200.00"

      assert_text "Linked $200.00 to Zalando order. $70.00 of the refund is left"
      find("button[data-action='DS--dialog#close']").click
    end

    assert_no_selector "turbo-frame#modal dialog[open]"
    parts = big.reload.child_entries.order(:amount).to_a
    assert_equal [ -200, -70, -30 ], parts.map(&:amount)
    assert_equal small.transaction, parts.find { |part| part.amount == -30 }.transaction.refund_as_inflow.outflow_transaction
    assert_equal @purchase.transaction, parts.find { |part| part.amount == -200 }.transaction.refund_as_inflow.outflow_transaction
    assert_nil parts.find { |part| part.amount == -70 }.transaction.refund_as_inflow
  end

  test "Escape after linking part of a refund refreshes the list behind the dialog" do
    create_transaction(account: accounts(:depository), name: "Store refund", amount: -300, date: 1.day.ago.to_date)

    visit transactions_path
    click_on "Store refund"
    within "turbo-frame#drawer" do
      find("summary", text: /#{I18n.t("transactions.show.settings")}/i).click
      click_on I18n.t("transactions.show.refund_link_button")
    end
    within "turbo-frame#modal dialog[open]" do
      find("input[name=q]").fill_in(with: "Zalando order")
      within("#refund_purchases") { click_on I18n.t("refunds.purchases.choose") }
      click_on "Link $200.00"
      assert_text "$100.00 of the refund is left"
    end

    page.send_keys :escape

    assert_no_selector "turbo-frame#modal dialog[open]"
    assert_no_selector "turbo-frame#drawer dialog[open]"
    assert_text "Fully refunded"
  end

  test "link a suggested refund from its pill" do
    Refund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "pending")

    visit transactions_path
    find("[data-testid='refund-suggestion-pill']").click

    within "turbo-frame#modal dialog[open]" do
      assert_text "Zalando order"
      assert_button I18n.t("refunds.confirm.not_a_refund")
      click_on I18n.t("refunds.confirm.submit")
    end

    assert_text I18n.t("refunds.create.success")
    assert_equal @purchase.transaction, @refund.transaction.reload.refund_as_inflow.outflow_transaction
    assert @refund.transaction.refund?
  end

  test "turn refund and transfer suggestions on and off on the Auto Matches page" do
    family = users(:family_admin).family
    family.update!(refund_suggestions_enabled: true)
    visit auto_matches_path

    find("label[for='suggest_refunds']").click
    assert_text I18n.t("auto_matches.update_settings.settings_updated")
    assert_not family.reload.refund_suggestions_enabled?
    assert_not family.auto_match_transfers_disabled?

    visit auto_matches_path
    find("label[for='suggest_refunds']").click
    assert_text I18n.t("auto_matches.update_settings.settings_updated")
    assert family.reload.refund_suggestions_enabled?

    visit auto_matches_path
    find("label[for='auto_match_transfers_enabled']").click
    assert_text I18n.t("auto_matches.update_settings.settings_updated")
    assert family.reload.auto_match_transfers_disabled?
    assert family.refund_suggestions_enabled?
  end

  test "turning down a refund on the Auto Matches page stays on its tab" do
    Refund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "pending")
    @refund.account.family.update_columns(refund_suggestions_enabled: true)

    visit auto_matches_path
    assert_no_text "Zalando return"
    find("[role=tab]", text: "Refunds (1)").click
    assert_text "Zalando return"
    find("button[aria-label='#{I18n.t("transactions.refund_suggestion_match.reject")}']").click

    assert_text I18n.t("refund_suggestions.destroy.success")
    assert_selector "[role=tab][aria-selected=true]", text: "Refunds (0)"
    assert_text I18n.t("auto_matches.refunds.empty_title")
  end

  test "the check mark on the Auto Matches page links a suggested refund" do
    @purchase.update!(amount: 80)
    Refund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "pending")

    visit auto_matches_path(tab: "refunds")
    find("button[aria-label='#{I18n.t("refunds.confirm.submit")}']").click

    assert_text I18n.t("refunds.create.success")
    assert_current_path auto_matches_path(tab: "refunds")
    assert_equal @purchase.transaction, @refund.transaction.reload.refund_as_inflow.outflow_transaction
    assert @refund.transaction.refund?
  end

  test "split a refunded purchase, giving its refund to a new part, then remove that part" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    visit transactions_path
    click_on "Zalando order"
    within "turbo-frame#drawer" do
      find("summary", text: /#{I18n.t("transactions.show.settings")}/i).click
      click_on I18n.t("splits.show.button")
    end

    within "turbo-frame#modal dialog[open]" do
      click_on I18n.t("splits.new.add_row")
      rows = all("[data-split-transaction-target='row']", minimum: 2)
      rows[0].find("[data-split-transaction-target='amountInput']").fill_in(with: "-80")
      within(rows[1]) do
        find("[data-split-transaction-target='nameInput']").fill_in(with: "Shoes")
        find("[data-split-transaction-target='amountInput']").fill_in(with: "-120")
        find("input[type=radio]").click
      end

      # Removing the part that holds the refund gives it back to the first part.
      rows[1].find("[aria-label='#{I18n.t("splits.new.remove_row")}']").click
      assert rows[0].find("input[type=radio]").checked?

      click_on I18n.t("splits.new.add_row")
      rows = all("[data-split-transaction-target='row']", minimum: 2)
      within(rows[1]) do
        find("[data-split-transaction-target='nameInput']").fill_in(with: "Shoes")
        find("[data-split-transaction-target='amountInput']").fill_in(with: "-120")
        find("input[type=radio]").click
      end
      click_button I18n.t("splits.new.submit")
    end

    # The new row, not the notice: a refresh after the account's sync can clear that.
    assert_selector "main a", text: "Shoes"
    shoes = @purchase.reload.child_entries.find_by!(name: "Shoes")
    assert_equal shoes.transaction, @refund.transaction.reload.refund_as_inflow.outflow_transaction
  end
end
