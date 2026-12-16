require "test_helper"

# Every AI feature runs only under its row on the family's AI features page, and each row stands
# alone: turning one off stops its features and no others. The check is the router's, so work
# queued before a row was turned off is refused when it runs.
class AiConsentTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    use_ai_routes
  end

  test "every feature is under one of the page's six rows, or a shadow of one" do
    assert_equal Ai::Routes::CONSENT_ROWS.sort, Ai::Routes.consent_keys.sort
    Ai::Routes.features.each do |feature|
      assert_includes Ai::Routes::CONSENT_ROWS, Ai::Routes.row_key(feature), feature
    end
  end

  test "turning one row off stops its features and leaves every other running" do
    Ai::Routes::CONSENT_ROWS.each do |key|
      @family.withdraw_ai_consent!(key)

      Ai::Routes.features.each do |feature|
        runs = Ai::Routes.consent_key(feature) != key
        assert_equal runs, Ai.available?(feature, family: @family, user: @user), "#{key} off: #{feature}"
      end

      @family.consent_ai!(key, by: @user)
    end
  end

  test "categorization queued before the row was turned off sends nothing when it runs" do
    transaction = transactions(:one)
    requests = stub_ai(:categorize) { flunk "sent after the row was turned off" }
    Ai::GenerationRun.enqueue(:categorize, family: @family, ids: [ transaction.id ])

    @family.withdraw_ai_consent!(:categorize)
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) until enqueued_jobs.empty?

    assert_empty requests
  end
end
