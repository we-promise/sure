require "test_helper"

class Zakah::NeedsAnswersViewTest < ActionView::TestCase
  helper ZakahHelper

  test "counts accounts missing a kind and opens the accounts form" do
    account = accounts(:investment)
    line = Zakah::NetWealth::Line.new(
      account: account, value: nil, ruling_key: nil, treatment: nil, debt_offset: nil, history_starts_on: nil,
      gaps: [ Zakah::Gap.new(reason: :missing_asset_kind, subject: account) ]
    )

    render partial: "zakah/needs_answers", locals: { breakdown: breakdown_with([ line ]) }

    assert_includes rendered, I18n.t("zakah.needs_answers.kinds", count: 1)
    assert_select "a[href=?][data-turbo-frame=modal]", edit_zakah_accounts_path
  end

  test "renders nothing when no answer is missing" do
    render partial: "zakah/needs_answers", locals: { breakdown: breakdown_with([]) }

    assert_empty rendered.strip
  end

  private
    def breakdown_with(lines)
      Zakah::NetWealth::Breakdown.new(lines: lines, zakatable_total: nil, eligible_debt: nil, surplus_assets: nil,
                                      earned_interest: nil, interest_owed: nil, gaps: [])
    end
end
