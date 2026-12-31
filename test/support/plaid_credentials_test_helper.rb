# Plaid key sets are built inline rather than as fixtures: a set in a fixture
# family would put the key picker in front of every Plaid link test.
module PlaidCredentialsTestHelper
  def create_plaid_credential(family: families(:dylan_family), owner: users(:family_admin), name: "Team #{SecureRandom.hex(3)}", plaid_region: "us", environment: "sandbox")
    family.plaid_credentials.create!(
      name: name,
      owner: owner,
      plaid_region: plaid_region,
      environment: environment,
      client_id: "client-#{SecureRandom.hex(4)}",
      secret: "secret-#{SecureRandom.hex(4)}"
    )
  end

  # The client a key set builds, matched on the set's own client id so a test
  # fails if a call goes out with any other keys.
  def stub_plaid_client_for(plaid_credential)
    client = mock("Plaid client for #{plaid_credential.name}")
    Provider::Plaid.stubs(:new)
      .with { |config, *| config.api_key["PLAID-CLIENT-ID"] == plaid_credential.client_id }
      .returns(client)
    client
  end
end
