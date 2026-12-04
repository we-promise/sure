require "test_helper"

class Zakat::RemindersControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
  end

  test "shows the banner when zakat is due" do
    Zakat::Calculator.any_instance.stubs(:result).returns(Zakat::Result.sample(currency: "USD"))

    get zakat_reminder_url

    assert_response :success
    assert_select "turbo-frame#zakat_reminder [data-testid=zakat-reminder]"
  end

  test "shows nothing when there is nothing to remind" do
    result = Zakat::Result.sample(currency: "USD").with(status: :below_nisab)
    Zakat::Calculator.any_instance.stubs(:result).returns(result)

    get zakat_reminder_url

    assert_response :success
    assert_select "turbo-frame#zakat_reminder"
    assert_select "[data-testid=zakat-reminder]", count: 0
  end

  test "a calculation error never breaks the dashboard frame" do
    Zakat::Calculator.any_instance.stubs(:result).raises(StandardError, "boom")

    get zakat_reminder_url

    assert_response :success
    assert_select "[data-testid=zakat-reminder]", count: 0
  end
end
