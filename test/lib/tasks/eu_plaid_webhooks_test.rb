# frozen_string_literal: true

require "test_helper"
require_relative "../../support/plaid_credentials_test_helper"

RakeTaskTestHelper.load_task("data_migration:eu_plaid_webhooks", "data_migration")

class EuPlaidWebhooksTest < ActiveSupport::TestCase
  include PlaidCredentialsTestHelper

  setup do
    RakeTaskTestHelper.prepare("data_migration:eu_plaid_webhooks")
    @plaid_item = plaid_items(:one)
    @plaid_item.family.update!(country: "FR")
  end

  test "an EU item on a key set has its webhook moved with that set's keys" do
    plaid_credential = create_plaid_credential(plaid_region: "eu")
    @plaid_item.update!(plaid_region: "eu", plaid_credential: plaid_credential)
    Provider::Registry.stubs(:plaid_provider_for_region).with("eu").returns(nil)
    client = mock("Plaid API client")
    stub_plaid_client_for(plaid_credential).stubs(:client).returns(client)
    client.expects(:item_webhook_update)
      .with { |request| request.access_token == @plaid_item.access_token }
      .once

    capture_io { Rake::Task["data_migration:eu_plaid_webhooks"].invoke }
  end

  test "an EU item without a key set uses the instance's EU keys" do
    @plaid_item.update!(plaid_region: "eu")
    client = mock("Plaid API client")
    instance_provider = mock("instance EU provider")
    instance_provider.stubs(:client).returns(client)
    Provider::Registry.stubs(:plaid_provider_for_region).with("eu").returns(instance_provider)
    client.expects(:item_webhook_update)
      .with { |request| request.access_token == @plaid_item.access_token }
      .once

    capture_io { Rake::Task["data_migration:eu_plaid_webhooks"].invoke }
  end
end
