require "application_system_test_case"

class ZakatReviewsTest < ApplicationSystemTestCase
  test "analyzes dated savings, saves the estimate and renders Arabic on a narrow dark layout" do
    user = users(:family_admin)
    user.update!(locale: "en", preferences: user.preferences.to_h.merge("preview_features_enabled" => true))
    date = Date.new(2024, 6, 1)
    opening = Date.new(2023, 5, 1)
    account = user.family.accounts.create!(name: "Hawl savings", owner: user, currency: "USD", balance: 15_000,
      accountable: Depository.new, status: "active")
    account.entries.create!(date: opening, name: "Opening cash", amount: 0, currency: "USD", entryable: Valuation.new(kind: "opening_anchor"))
    account.entries.create!(date: opening + 1, name: "Old savings", amount: -12_000, currency: "USD", entryable: Transaction.new)
    account.entries.create!(date: date - 2, name: "Gift", amount: -3_000, currency: "USD", entryable: Transaction.new)
    account.balances.create!(date: date, currency: "USD", balance: 15_000, start_cash_balance: 15_000)
    (opening...date).each do |day|
      ExchangeRate.find_or_create_by!(from_currency: "XAU", to_currency: "USD", date: day) { |rate| rate.rate = "3110.34768" }
    end

    sign_in user
    visit reports_path
    click_link I18n.t("zakat.title", locale: :en)
    assert_current_path zakat_reviews_path, wait: 45
    click_link I18n.t("zakat.start", locale: :en)
    assert_current_path new_zakat_review_path, wait: 45
    find("input[name=assessment_date]").set(date)
    find("input[name='review[gold_price]']").set(100)
    find("input[name='review[quote_source]']").set("Dated quote")
    find("summary", text: "Hawl savings").click
    find("select[name='accounts[#{account.id}][kind]']").find("option[value=cash]").select_option
    click_button I18n.t("zakat.hawl.analyze", locale: :en)

    assert_selector "#hawl-heading", text: I18n.t("zakat.hawl.title", locale: :en), wait: 45
    within "section[aria-labelledby=hawl-heading]" do
      assert_selector "meter[aria-labelledby=hawl-total-mature][value='12000.0']"
      assert_selector "meter[aria-labelledby=hawl-total-pending][value='3000.0']"
      find("summary", text: "Hawl savings").click
      assert_text "Old savings"
      assert_text "Gift"
    end
    find("input[type=checkbox][name='review[confirmed]']").check
    click_button I18n.t("zakat.calculate", locale: :en)
    assert_selector "h2", text: I18n.t("zakat.total", locale: :en), wait: 45
    review = ZakatReview.find_by!(user: user)
    assert_equal 300, review.snapshot.fetch("total").to_d

    user.update!(locale: "ar")
    page.current_window.resize_to(410, 900)
    visit zakat_review_path(review)
    page.execute_script("document.documentElement.dataset.theme = 'dark'")
    assert_selector "html[dir=rtl][data-theme=dark]"
    find("#zakat-hawl-details > summary").click
    assert_selector "#hawl-heading", text: I18n.t("zakat.hawl.title", locale: :ar)
    assert evaluate_script("document.querySelector('#hawl-heading').parentElement.scrollWidth <= document.querySelector('#hawl-heading').parentElement.clientWidth")
  end
end
