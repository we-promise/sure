require "test_helper"
require_relative "../support/plaid_credentials_test_helper"

class PlaidCredentialTest < ActiveSupport::TestCase
  include PlaidCredentialsTestHelper

  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @member = users(:family_member)
  end

  test "provider uses the set's own keys and environment" do
    plaid_credential = create_plaid_credential(environment: "production")

    # The instance's keys are left as they were.
    provider = assert_no_changes -> { Rails.application.config.plaid&.api_key&.dup } do
      plaid_credential.provider
    end
    config = provider.client.api_client.config

    assert_equal plaid_credential.client_id, config.api_key["PLAID-CLIENT-ID"]
    assert_equal plaid_credential.secret, config.api_key["PLAID-SECRET"]
    assert_equal Plaid::Configuration::Environment["production"], config.server_index
    assert_equal :us, provider.region
  end

  test "environment must be one Plaid knows" do
    plaid_credential = @family.plaid_credentials.new(name: "Team", owner: @admin, client_id: "client-a", secret: "secret-a", environment: "development")

    assert_not plaid_credential.valid?
    assert plaid_credential.errors[:environment].any?
  end

  test "name is unique within a family" do
    create_plaid_credential(name: "Team")
    duplicate = @family.plaid_credentials.new(name: "Team", owner: @admin, client_id: "client-b", secret: "secret-b")

    assert_not duplicate.valid?
    assert duplicate.errors[:name].any?
  end

  test "client id and secret are saved without surrounding whitespace" do
    plaid_credential = @family.plaid_credentials.create!(name: "Pasted Team", owner: @admin, client_id: " client-pasted\n", secret: "\tsecret-pasted \r\n")

    assert_equal "client-pasted", plaid_credential.reload.client_id
    assert_equal "secret-pasted", plaid_credential.secret

    plaid_credential.update!(secret: "secret-rotated\n")
    assert_equal "secret-rotated", plaid_credential.reload.secret
  end

  test "owner defaults to the current user" do
    Current.session = @member.sessions.create!

    plaid_credential = @family.plaid_credentials.create!(name: "Member Team", client_id: "client-m", secret: "secret-m")

    assert_equal @member, plaid_credential.owner
  ensure
    Current.reset
  end

  test "owner must belong to the family" do
    plaid_credential = @family.plaid_credentials.new(name: "Team", owner: users(:empty), client_id: "client-a", secret: "secret-a")

    assert_not plaid_credential.valid?
    assert plaid_credential.errors[:owner].any?
  end

  test "only admins may use or manage a set, whoever owns it" do
    admins = create_plaid_credential(owner: @admin)
    members = create_plaid_credential(owner: @member)

    assert_equal [ admins, members ].sort_by(&:id), @family.plaid_credentials.usable_by(@admin).sort_by(&:id)
    assert members.manageable_by?(@admin)

    assert_empty @family.plaid_credentials.usable_by(@member)
    assert_not members.manageable_by?(@member)
    assert_empty @family.plaid_credentials.usable_by(nil)
  end

  # An access token only works with the client, region and environment that made it.
  test "client id, region and environment are fixed once an item uses the set" do
    plaid_credential = create_plaid_credential
    link_item(plaid_credential)

    plaid_credential.client_id = "client-other"
    plaid_credential.environment = "production"
    assert_not plaid_credential.valid?
    assert plaid_credential.errors.of_kind?(:client_id, :locked_while_in_use)
    assert plaid_credential.errors.of_kind?(:environment, :locked_while_in_use)

    plaid_credential.reload.plaid_region = "eu"
    assert_not plaid_credential.valid?
    assert plaid_credential.errors.of_kind?(:plaid_region, :locked_while_in_use)
  end

  test "the secret and name may change while an item uses the set" do
    plaid_credential = create_plaid_credential
    link_item(plaid_credential)

    assert plaid_credential.update(name: "Renamed", secret: "secret-rotated")
  end

  test "client id may change while no item uses the set" do
    plaid_credential = create_plaid_credential

    assert plaid_credential.update(client_id: "client-other", environment: "production")
  end

  # EU keys only connect banks for a family in the EU.
  test "a set is for the EU only in a family in the EU" do
    eu_set = @family.plaid_credentials.new(name: "EU Team", owner: @admin, plaid_region: "eu", client_id: "client-eu", secret: "secret-eu")
    assert_not eu_set.valid?
    assert eu_set.errors.of_kind?(:plaid_region, :eu_family_only)

    @family.update!(country: "FR")
    assert eu_set.save

    # The set keeps its region, and stays editable, if the family moves.
    @family.update!(country: "US")
    assert eu_set.reload.update(name: "Renamed EU Team")
  end

  test "a set can't move to the EU region outside the EU" do
    plaid_credential = create_plaid_credential

    assert_not plaid_credential.update(plaid_region: "eu")
    assert plaid_credential.errors.of_kind?(:plaid_region, :eu_family_only)
  end

  test "a set in use cannot be destroyed" do
    plaid_credential = create_plaid_credential
    link_item(plaid_credential)

    assert_no_difference "PlaidCredential.count" do
      assert_not plaid_credential.destroy
    end
  end

  test "secret is encrypted at rest" do
    skip "Encryption not configured" unless PlaidCredential.encryption_ready?

    plaid_credential = create_plaid_credential
    stored = PlaidCredential.connection.select_value(
      PlaidCredential.where(id: plaid_credential.id).select(:secret).to_sql
    )

    assert_not_equal plaid_credential.secret, stored
    assert_equal plaid_credential.secret, PlaidCredential.find(plaid_credential.id).secret
  end

  private
    def link_item(plaid_credential)
      @family.plaid_items.create!(
        name: "Linked Bank",
        plaid_id: "item_#{SecureRandom.hex(6)}",
        access_token: "access-#{SecureRandom.hex(6)}",
        plaid_credential: plaid_credential
      )
    end
end
