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
    assert_equal Ai::Routes::CONSENT_ROWS.sort, Ai::Routes.features.map { Ai::Routes.row_key(_1) }.uniq.sort
    Ai::Routes.features.each do |feature|
      assert_includes Ai::Routes::CONSENT_ROWS, Ai::Routes.row_key(feature), feature
    end
  end

  test "Documents sends chunks to an embedding model and whole files to a vector store, and a move between them asks again" do
    @family.consent_ai!(%i[embed], by: @user)
    assert_includes Ai::Routes.sends_for(:embed, family: @family), :document_chunks
    assert Ai.available?(:embed, family: @family)

    Ai::Routes.stubs(:embed_on_vector_store?).returns(true)
    assert_equal %i[whole_documents search_query], Ai::Routes.sends_for(:embed, family: @family)
    assert_equal :consent_outdated, Ai.availability(:embed, family: @family).reason

    @family.consent_ai!(%i[embed], by: @user)
    assert Ai.available?(:embed, family: @family)
  end

  test "the upgrade's Documents consent covers both stores, so no household is asked again" do
    @family.update!(ai_consents: { "embed" => { "sends" => %w[document_chunks whole_documents search_query], "at" => Time.current.iso8601, "by" => nil } })

    assert Ai.available?(:embed, family: @family)
    Ai::Routes.stubs(:embed_on_vector_store?).returns(true)
    assert Ai.available?(:embed, family: @family)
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
    # Uncategorised, so the categorizer would send it: a categorised one never reaches consent.
    transaction = transactions(:one).tap { _1.update!(category: nil) }
    requests = stub_ai(:categorize, returns: { "categorizations" => [] })
    Ai::GenerationRun.enqueue(:categorize, family: @family, ids: [ transaction.id ])
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) until enqueued_jobs.empty?
    assert_not_empty requests, "with the row on, the transaction is sent"

    requests.clear
    Ai::GenerationRun.enqueue(:categorize, family: @family, ids: [ transaction.id ])
    @family.withdraw_ai_consent!(:categorize)
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) until enqueued_jobs.empty?

    assert_empty requests
  end

  test "a member a family admin turned AI off for is refused whatever they start, and nothing else stops" do
    member = users(:family_member)
    member.update!(ai_allowed: false)
    started_by_people, in_the_background = Ai::Routes.features.partition { Ai::Routes.fetch(_1)[:consent] == :user }

    assert_includes started_by_people, :extract_pdf
    started_by_people.each do |feature|
      assert_equal :blocked_by_admin, Ai.availability(feature, family: @family, user: member).reason, feature
      assert Ai.available?(feature, family: @family, user: @user), feature
    end
    in_the_background.each { assert Ai.available?(_1, family: @family, user: member), _1 }
  end

  test "an admin is never blocked" do
    @user.update!(ai_allowed: false)

    assert_not @user.ai_blocked?
    assert Ai.available?(:chat, family: @family, user: @user)
  end
end
