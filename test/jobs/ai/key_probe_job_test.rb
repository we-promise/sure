require "test_helper"

class Ai::KeyProbeJobTest < ActiveJob::TestCase
  include AiTestHelper

  setup do
    @family = families(:dylan_family)
    @credential = @family.ai_endpoint_credentials.create!(ai_endpoint: ai_endpoints(:openai), api_key: "family-key", check_result: "checking")
  end

  test "it checks the endpoint with the household's key, stores the result and replaces the key's status on the page" do
    probed = nil
    AiHealth::Probe.any_instance.stubs(:llm).with { |**args| probed = args }
                   .returns(AiHealth::Probe::Result.new(status: :passing, checked_at: Time.current, failure_code: nil, http_status: nil))

    Turbo::StreamsChannel.expects(:broadcast_replace_to)
                         .with([ @family, :ai_keys ], has_entries(target: "status_ai_endpoint_credential_#{@credential.id}", partial: "settings/ai/keys/status"))

    Ai::KeyProbeJob.perform_now(@credential.id)

    assert_equal "family-key", probed[:access_token]
    assert_equal "gpt-4.1-mini", probed[:model], "the endpoint's first model, as the household has none of its own there"
    assert @credential.reload.working?
    assert_includes ApplicationController.render(partial: "settings/ai/keys/status", locals: { credential: @credential }), "Working"
  end

  test "a failed check is stored as the failure, in words on the page" do
    AiHealth::Probe.any_instance.stubs(:llm).returns(AiHealth::Probe::Result.new(status: :failing, checked_at: Time.current, failure_code: :unauthorized, http_status: 401))

    Ai::KeyProbeJob.perform_now(@credential.id)

    assert_equal "unauthorized", @credential.reload.failure
  end

  test "a check of a key replaced while it ran stores and shows nothing" do
    AiHealth::Probe.any_instance.stubs(:llm).with do |**|
      AiEndpointCredential.find(@credential.id).update!(api_key: "replaced", check_result: "checking")
      true
    end.returns(AiHealth::Probe::Result.new(status: :failing, checked_at: Time.current, failure_code: :unauthorized, http_status: 401))
    Turbo::StreamsChannel.expects(:broadcast_replace_to).never

    Ai::KeyProbeJob.perform_now(@credential.id)

    assert @credential.reload.checking?
  end

  test "a key whose provider has since moved to this server's network is never sent" do
    @credential.ai_endpoint.update!(location: "local", base_url: "http://llm.lan/v1")
    AiHealth::Probe.any_instance.expects(:llm).never

    Ai::KeyProbeJob.perform_now(@credential.id)
  end

  test "the queued job carries the credential's id, never the key, and runs on an AI worker" do
    assert_enqueued_with(job: Ai::KeyProbeJob, args: [ @credential.id ], queue: "ai_interactive") { Ai::KeyProbeJob.perform_later(@credential.id) }
    assert_not_includes enqueued_jobs.map { _1[:args] }.flatten.map(&:to_s), "family-key"
  end
end
