require "test_helper"

class Zakat::QuestionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    ensure_tailwind_build
  end

  test "requires sign in" do
    get zakat_question_url

    assert_redirected_to new_session_url
  end

  test "shows the question box with examples" do
    sign_in @user

    get zakat_question_url

    assert_response :success
    assert_select "input[name=q]"
  end

  test "answers with the matching rule and its sources" do
    sign_in @user

    get zakat_question_url(q: "المرأة عندها ذهب بتلبسه عليه زكاة؟")

    assert_response :success
    assert_select "h2", text: Zakat::Rules.find("R10").title_for(:ar)
    assert_select "a[href^='https://']"
  end

  test "sends an uncovered question to an official fatwa body" do
    sign_in @user

    get zakat_question_url(q: "zzqx")

    assert_response :success
    assert_select "#zakat_ask_scholar a[href='#{Zakat::FatwaBodies.all.first.url}']"
    assert_select "#zakat_ask_scholar a[href^='tel:']"
    assert_select "#zakat_ask_scholar a[href='#{zakat_inquiries_path(q: "zzqx")}']"
  end

  test "does not show the fatwa bodies when a rule answers" do
    sign_in @user

    get zakat_question_url(q: "المرأة عندها ذهب بتلبسه عليه زكاة؟")

    assert_select "#zakat_ask_scholar", count: 0
  end
end
