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
