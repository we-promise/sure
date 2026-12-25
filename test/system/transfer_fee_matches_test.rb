require "application_system_test_case"

class TransferFeeMatchingTest < ApplicationSystemTestCase
  include EntriesTestHelper

  test "reviews the fee before matching two imported transactions" do
    sign_in user = users(:family_admin)
    debit = create_transaction(name: "Wire to savings", amount: 102)
    credit = create_transaction(account: accounts(:connected), name: "Wire received", amount: -100)
    fee = create_transaction(name: "Outgoing wire fee", amount: 2)

    [ false, true ].each do |compact|
      user.update!(preferences: user.preferences.merge("preview_features_enabled" => true, "transactions_compact" => compact))
      [ 375, 1400 ].each do |width|
        page.current_window.resize_to(width, 900)
        visit transactions_url
        within "turbo-frame##{dom_id(debit)}" do
          find("a, p", exact_text: debit.name, match: :first).click
        end
        find("#drawer summary", text: /settings/i).click
        click_on I18n.t("transactions.show.open_matcher")
        assert_button I18n.t("transfer_matches.matching_fields.create_new_transaction")
        click_on I18n.t("transfer_matches.new.review_fee")
        within "turbo-frame#modal dialog" do
          assert_text "Wire received"
          assert_text "Outgoing wire fee"
          assert_no_selector "input:checked"
          assert_equal 0, evaluate_script("document.querySelector('#modal dialog').scrollWidth - document.querySelector('#modal dialog').clientWidth")
        end
      end
    end

    choose dom_id(fee, :link)
    click_button I18n.t("transfer_matches.review_fee.confirm")
    assert_text I18n.t("transfer_matches.create.success")
    assert_equal fee.transaction, credit.transaction.reload.transfer.matched_fee_transaction
    assert_equal 102, debit.reload.amount + fee.reload.amount
  end
end
