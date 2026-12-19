require "application_system_test_case"

class ReimbursementsTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    @bill = create_transaction(amount: 90, name: "Group dinner", account: accounts(:depository), category: categories(:food_and_drink))
    @repayment = create_transaction(amount: -60, name: "Repayment from Sam", account: accounts(:depository))
  end

  test "groups a repayment with an expense and ungroups it" do
    visit new_transaction_reimbursement_path(@bill)

    within "dialog" do
      check dom_id(@repayment, :reimbursement)
      click_button I18n.t("reimbursements.new.submit")
    end

    # Wait for the redirect before reading the DB. The flash is not a reliable
    # signal: the morph refresh after the account sync can clear it. Back on the
    # new page, a grouped transaction redirects on to edit.
    assert_current_path edit_transaction_reimbursement_path(@bill)
    assert @bill.reload.split_parent?
    assert @repayment.reload.excluded?

    visit transaction_path(@repayment)

    within "dialog" do
      assert_text I18n.t("reimbursements.summary.title")
      click_button I18n.t("reimbursements.summary.ungroup")
    end
    within "#confirm-dialog" do
      click_button I18n.t("reimbursements.summary.ungroup")
    end

    assert_current_path transactions_path
    assert_not @bill.reload.split_parent?
    assert_not @repayment.reload.excluded?
  end

  test "searching keeps the transactions already ticked" do
    taxi = create_transaction(amount: 30, name: "Taxi home", account: accounts(:depository))
    visit transactions_path
    page.execute_script("document.querySelector('turbo-frame#modal').src = '#{new_transaction_reimbursement_path(@bill)}'")

    within "dialog" do
      check dom_id(taxi, :reimbursement)
      fill_in "q", with: "repayment"
      find_field("q").send_keys(:enter)

      assert_no_text "Starbucks"
      assert_checked_field dom_id(taxi, :reimbursement)
      check dom_id(@repayment, :reimbursement)
      click_button I18n.t("reimbursements.new.submit")
    end

    # Opened over the transactions page, the form redirects back to it; wait for the
    # dialog to go before reading the DB.
    assert_no_text I18n.t("reimbursements.new.title")
    assert_equal [ @bill, taxi, @repayment ].map(&:id).sort, @bill.reload.reimbursement.entries.pluck(:id).sort
  end

  test "show more reaches a transaction past the limit and keeps the ticked ones" do
    taxi = create_transaction(amount: 30, name: "Taxi home", account: accounts(:depository), date: @bill.date)
    Reimbursement::CANDIDATE_LIMIT.times { create_transaction(amount: 5, name: "Coffee", date: @bill.date + 1.day, account: accounts(:depository)) }
    @repayment.update!(date: @bill.date - 60.days)
    visit transactions_path
    page.execute_script("document.querySelector('turbo-frame#modal').src = '#{new_transaction_reimbursement_path(@bill)}'")

    within "dialog" do
      check dom_id(taxi, :reimbursement)
      assert_no_field dom_id(@repayment, :reimbursement)
      click_button I18n.t("reimbursements.form.show_more")

      assert_checked_field dom_id(taxi, :reimbursement)
      check dom_id(@repayment, :reimbursement)
      click_button I18n.t("reimbursements.new.submit")
    end

    assert_no_text I18n.t("reimbursements.new.title")
    assert_equal [ @bill, taxi, @repayment ].map(&:id).sort, @bill.reload.reimbursement.entries.pluck(:id).sort
  end

  private
    def dom_id(record, prefix)
      ActionView::RecordIdentifier.dom_id(record, prefix)
    end
end
