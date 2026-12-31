require "test_helper"
require_relative "../support/plaid_credentials_test_helper"

class WebhooksControllerTest < ActionDispatch::IntegrationTest
  include PlaidCredentialsTestHelper

  setup do
    @plaid_item = plaid_items(:one)
  end

  test "a Plaid webhook is verified with the keys of the item it names" do
    plaid_credential = create_plaid_credential
    @plaid_item.update!(plaid_credential: plaid_credential)
    body = webhook_body(@plaid_item.plaid_id)
    Provider::Registry.expects(:plaid_provider_for_region).never
    stub_plaid_client_for(plaid_credential).expects(:validate_webhook!).with("signed-jwt", body).once

    post webhooks_plaid_url, params: body, headers: webhook_headers

    assert_response :ok
  end

  test "a Plaid webhook for an item on the instance's keys is verified with them" do
    body = webhook_body(@plaid_item.plaid_id)
    instance_provider = mock
    Provider::Registry.expects(:plaid_provider_for_region).with(:us).returns(instance_provider)
    instance_provider.expects(:validate_webhook!).with("signed-jwt", body).once

    post webhooks_plaid_url, params: body, headers: webhook_headers

    assert_response :ok
  end

  test "a Plaid webhook for an unknown item falls back to the instance's keys" do
    body = webhook_body("item_unknown")
    instance_provider = mock
    Provider::Registry.expects(:plaid_provider_for_region).with(:us).returns(instance_provider)
    instance_provider.expects(:validate_webhook!).with("signed-jwt", body).once

    post webhooks_plaid_url, params: body, headers: webhook_headers

    assert_response :ok
  end

  test "a Plaid EU webhook falls back to the instance's EU keys" do
    body = webhook_body("item_unknown")
    instance_provider = mock
    Provider::Registry.expects(:plaid_provider_for_region).with(:eu).returns(instance_provider)
    instance_provider.expects(:validate_webhook!).with("signed-jwt", body).once

    post webhooks_plaid_eu_url, params: body, headers: webhook_headers

    assert_response :ok
  end

  test "a Plaid EU webhook is verified with the keys of the EU item it names" do
    @plaid_item.family.update!(country: "FR")
    plaid_credential = create_plaid_credential(plaid_region: "eu")
    @plaid_item.update!(plaid_region: "eu", plaid_credential: plaid_credential)
    body = webhook_body(@plaid_item.plaid_id)
    Provider::Registry.expects(:plaid_provider_for_region).never
    stub_plaid_client_for(plaid_credential).expects(:validate_webhook!).with("signed-jwt", body).once

    post webhooks_plaid_eu_url, params: body, headers: webhook_headers

    assert_response :ok
  end

  test "a Plaid webhook is refused when there are no keys to verify it with" do
    Provider::Registry.stubs(:plaid_provider_for_region).with(:us).returns(nil)
    PlaidItem::WebhookProcessor.expects(:new).never

    post webhooks_plaid_url, params: webhook_body("item_unknown"), headers: webhook_headers

    assert_response :bad_request
  end

  test "a Plaid webhook that fails verification is refused" do
    plaid_credential = create_plaid_credential
    @plaid_item.update!(plaid_credential: plaid_credential)
    stub_plaid_client_for(plaid_credential).expects(:validate_webhook!).raises(JWT::VerificationError)
    PlaidItem::WebhookProcessor.expects(:new).never

    post webhooks_plaid_url, params: webhook_body(@plaid_item.plaid_id), headers: webhook_headers

    assert_response :bad_request
  end

  private
    def webhook_body(item_id)
      { webhook_type: "ITEM", webhook_code: "WEBHOOK_UPDATE_ACKNOWLEDGED", item_id: item_id }.to_json
    end

    def webhook_headers
      { "Plaid-Verification" => "signed-jwt", "CONTENT_TYPE" => "application/json" }
    end
end
