require "test_helper"

class Zakah::HawlViewTest < ActionView::TestCase
  helper ZakahHelper

  setup do
    @rules = Zakah::Madhabs::Islamweb.new
    Current.stubs(:family).returns(families(:dylan_family))
    families(:dylan_family).stubs(:date_format).returns("%d.%m.%Y")
  end

  test "explains the term and says there is no start date yet" do
    html = render_hawl(status)

    assert_includes html, I18n.t("zakah.hawl.explanation")
    assert_includes html, I18n.t("zakah.hawl.no_start_on")
    assert_not_includes html, "Hawl completes"
    assert_includes html, I18n.t("zakah.gaps.not_built")
  end

  test "shows the start date and the anniversary in Gregorian and Hijri, in the family's date format" do
    html = render_hawl(status(start_on: Date.new(2025, 6, 26), start_hijri: hijri(1447, 1, 1),
                              anniversary_on: Date.new(2026, 6, 16), anniversary_hijri: hijri(1448, 1, 1)))

    assert_select_in html, "[data-zakah-hawl=start] dd", text: "26.06.2025 (1 Muharram 1447 AH)"
    assert_select_in html, "[data-zakah-hawl=anniversary]", text: "Hawl completes on 16.06.2026 (1 Muharram 1448 AH)."
    assert_not_includes html, I18n.t("zakah.estimate_incomplete")
  end

  test "says when the hawl is complete" do
    html = render_hawl(status(start_on: Date.new(2024, 4, 9), start_hijri: hijri(1445, 9, 30),
                              anniversary_on: Date.new(2025, 3, 29), anniversary_hijri: hijri(1446, 9, 29), complete: true))

    assert_select_in html, "[data-zakah-hawl=anniversary]", text: "Hawl completed on 29.03.2025 (29 Ramadan 1446 AH)."
  end

  test "a date outside the calendar shows without a Hijri date, with the reason" do
    gap = Zakah::Gap.new(reason: :outside_calendar_range, subject: :hawl_start_on, on: Date.new(1900, 1, 1))

    html = render_hawl(status(start_on: Date.new(1900, 1, 1), gaps: [ gap ]))

    assert_select_in html, "[data-zakah-hawl=start] dd", text: "01.01.1900"
    assert_select_in html, "[data-zakah-hawl=anniversary]", count: 0
    assert_includes html, I18n.t("zakah.gaps.outside_calendar_range")
  end

  test "shows the found date next to the confirmed one, and links to the form" do
    html = render_hawl(status(start_on: Date.new(2025, 6, 26), start_hijri: hijri(1447, 1, 1))
                       .with(found_start_on: Date.new(2025, 6, 20)))

    assert_select_in html, "[data-zakah-hawl=found] dd", text: "20.06.2025"
    assert_select_in html, "[data-zakah-hawl=start] dd", text: "26.06.2025 (1 Muharram 1447 AH)"
    assert_select_in html, "a[href='#{edit_zakah_hawl_path}'][data-turbo-frame=modal]"
  end

  private
    def render_hawl(hawl) = render(partial: "zakah/hawl", locals: { hawl: hawl, rules: @rules })

    def hijri(year, month, day) = Zakah::HijriDate.new(year: year, month: month, day: day)

    def status(start_on: nil, start_hijri: nil, anniversary_on: nil, anniversary_hijri: nil, complete: false,
               gaps: start_on ? [] : [ Zakah::Gap::NOT_BUILT ])
      Zakah::Hawl::Status.new(found_start_on: nil, confirmed_start_on: start_on, anniversary_on: anniversary_on,
                              complete: complete, gaps: gaps, confirmed_start_hijri: start_hijri,
                              anniversary_hijri: anniversary_hijri)
    end

    def assert_select_in(html, selector, **options)
      assert_select Nokogiri::HTML::DocumentFragment.parse(html), selector, **options
    end
end
