require "application_system_test_case"

class AccountChartAxisLocaleTest < ApplicationSystemTestCase
  test "the balance chart writes its axis dates in the page's language" do
    user = users(:family_admin)
    user.update!(locale: "fr")
    sign_in user

    visit account_url(accounts(:depository))

    assert_selector "html[lang='fr']"
    # The browser abbreviates some months differently from the Rails catalog.
    month = Regexp.union(evaluate_script(<<~JS))
      Array.from({ length: 12 }, (_, i) =>
        new Intl.DateTimeFormat("fr", { month: "short" }).format(new Date(2000, i, 15)))
    JS
    assert_selector "#lineChart .tick text", text: /\A\d{2} #{month} \d{4}\z/, count: 2
  end
end
