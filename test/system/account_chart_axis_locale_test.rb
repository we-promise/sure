require "application_system_test_case"

class AccountChartAxisLocaleTest < ApplicationSystemTestCase
  test "the balance chart writes its axis dates in the page's language" do
    user = users(:family_admin)
    user.update!(locale: "fr")
    sign_in user

    visit account_url(accounts(:depository))

    assert_selector "html[lang='fr']"
    assert_selector "#lineChart .tick text", count: 2

    # Formatted by the browser, which abbreviates some months differently from
    # the Rails catalog, from the first and last dates the chart was given.
    first_label, last_label = evaluate_script(<<~JS)
      (() => {
        const { values } = JSON.parse(document.querySelector("#lineChart").dataset.timeSeriesChartDataValue);
        const format = new Intl.DateTimeFormat("fr", { day: "2-digit", month: "short", year: "numeric" });
        return [values[0], values[values.length - 1]].map(({ date }) => {
          const [year, month, day] = date.split("-").map(Number);
          return format.format(new Date(year, month - 1, day));
        });
      })()
    JS
    assert_selector "#lineChart .tick:first-of-type text", exact_text: first_label
    assert_selector "#lineChart .tick:last-of-type text", exact_text: last_label
  end
end
