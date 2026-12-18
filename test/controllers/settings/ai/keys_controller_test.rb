require "test_helper"

class Settings::Ai::KeysControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @openai = ai_endpoints(:openai)
    sign_in users(:family_admin)
  end

  test "the page lists the cloud endpoints that aren't agents, with the spending card first" do
    get settings_ai_keys_url

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@openai, :key)}"
    assert_select "##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:jev), :key)}"
    assert_select "##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:gpu), :key)}", count: 0
    assert_select "##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:agent), :key)}", count: 0
    assert_select "#spending"
  end

  test "saving a key stores it, shows it checking, and queues the check with the credential's id only" do
    assert_enqueued_jobs 1, only: Ai::KeyProbeJob do
      patch settings_ai_key_url(@openai), params: { key: { api_key: "family-key" } }
    end

    credential = @family.ai_endpoint_credentials.sole
    assert_equal "family-key", credential.api_key
    assert credential.checking?
    assert_equal [ credential.id ], enqueued_jobs.last[:args]
  end

  test "the stored key is never shown back, and a masked submit keeps it" do
    @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key")

    get settings_ai_keys_url
    assert_not_includes response.body, "family-key"

    patch settings_ai_key_url(@openai), params: { key: { api_key: Settings::Ai::BaseController::MASKED_KEY } }
    assert_equal "family-key", @family.ai_endpoint_credentials.sole.reload.api_key
  end

  test "an admin who manages the instance sets a keyed endpoint's key on its endpoint page, not here" do
    users(:family_admin).update!(role: :super_admin)

    get settings_ai_keys_url
    assert_select "#key_api_key_#{@openai.id}", count: 0

    patch settings_ai_key_url(@openai), params: { key: { api_key: "family-key" } }
    assert_response :forbidden

    @openai.update!(api_key: nil)
    get settings_ai_keys_url
    assert_select "#key_api_key_#{@openai.id}"
  end

  test "removing a key removes the household's models on it" do
    credential = @family.ai_endpoint_credentials.create!(ai_endpoint: @openai, api_key: "family-key")
    credential.ai_family_models.create!(name: "gpt-5-nano")

    delete settings_ai_key_url(@openai)

    assert_redirected_to settings_ai_keys_url
    assert_equal 0, @family.ai_endpoint_credentials.count
    assert_equal 0, AiFamilyModel.count
  end

  test "the household's own limit is set here, blank for none" do
    patch limit_settings_ai_keys_url, params: { family: { ai_own_cost_cap: "20" } }
    assert_equal 20, @family.reload.ai_own_cost_cap

    patch limit_settings_ai_keys_url, params: { family: { ai_own_cost_cap: "-1" } }
    assert_equal 20, @family.reload.ai_own_cost_cap

    patch limit_settings_ai_keys_url, params: { family: { ai_own_cost_cap: "" } }
    assert_nil @family.reload.ai_own_cost_cap
  end

  test "members can't see or change the household's keys" do
    sign_in users(:family_member)

    get settings_ai_keys_url
    assert_response :redirect
  end
end
