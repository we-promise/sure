require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::AssessmentsControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestData

  test "requires authentication and a per-user opt in" do
    get zakat_assessment_path
    assert_redirected_to new_session_url

    enable_zakat_preview(users(:family_admin))
    sign_in users(:family_member)
    get zakat_assessment_path
    assert_redirected_to root_path
  end

  test "rejects future or malformed assessment dates" do
    user = users(:empty)
    enable_zakat_preview(user)
    sign_in user

    get zakat_assessment_path(date: Date.current + 1)
    assert_response :bad_request
    get zakat_assessment_path(date: "2026-02-30")
    assert_response :bad_request
  end
end
