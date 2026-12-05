require "application_system_test_case"

class AutoMatchesTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @family.update!(require_transfer_match_confirmation: false)
  end

  test "an admin switches confirming matches first on and off by clicking the switch" do
    sign_in @user
    visit auto_matches_path

    find("label[for='require_transfer_match_confirmation']").click

    # The next click's value is rendered by the server, so it changes only once
    # the request has gone through.
    assert_selector "input[name='require_transfer_match_confirmation'][value='false']", visible: :all
    assert @family.reload.require_transfer_match_confirmation?

    find("label[for='require_transfer_match_confirmation']").click

    assert_selector "input[name='require_transfer_match_confirmation'][value='true']", visible: :all
    assert_not @family.reload.require_transfer_match_confirmation?
  end
end
