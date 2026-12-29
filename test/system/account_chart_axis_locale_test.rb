require "application_system_test_case"

class AccountChartAxisLocaleTest < ApplicationSystemTestCase
  test "the balance chart writes its axis dates in the page's language" do
    user = users(:family_admin)
    user.update!(locale: "fr")
    sign_in user

    visit account_url(accounts(:depository))

    assert_selector "html[lang='fr']"
    month = Regexp.union(I18n.t("date.abbr_month_names", locale: :fr).compact)
    assert_selector "#lineChart .tick text", text: /\A\d{2} #{month} \d{4}\z/, count: 2
  end
end
