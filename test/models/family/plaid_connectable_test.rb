require "test_helper"
require "ostruct"
require_relative "../../support/plaid_credentials_test_helper"

class Family::PlaidConnectableTest < ActiveSupport::TestCase
  include PlaidCredentialsTestHelper

  setup do
    @family = families(:dylan_family)
    @provider = mock
    Provider::Registry.stubs(:plaid_provider_for_region).with(:us).returns(@provider)
  end

  test "create_plaid_item! persists the institution id it is given" do
    stub_exchange

    item = @family.create_plaid_item!(
      public_token: "public-sandbox-1234",
      item_name: "Example Bank",
      region: :us,
      institution_id: "ins_example"
    )

    assert_equal "ins_example", item.institution_id
  end

  # institution_id is optional because this is a public model API and the column was
  # only ever populated during the first sync, by upsert_plaid_institution_snapshot!.
  # A caller that does not have the Link metadata must still be able to create an item.
  test "create_plaid_item! works without an institution id" do
    stub_exchange

    item = @family.create_plaid_item!(
      public_token: "public-sandbox-1234",
      item_name: "Example Bank",
      region: :us
    )

    assert_nil item.institution_id
    assert_equal "Example Bank", item.name
  end

  # A public token can only be exchanged by the client whose link token opened
  # Link, so the exchange and the new item both use the chosen set.
  test "create_plaid_item! exchanges with the chosen key set and records it" do
    plaid_credential = create_plaid_credential
    @provider.expects(:exchange_public_token).never
    stub_plaid_client_for(plaid_credential).expects(:exchange_public_token).with("public-sandbox-1234").returns(
      OpenStruct.new(access_token: "access-sandbox-set", item_id: "item-sandbox-set")
    )

    item = @family.create_plaid_item!(
      public_token: "public-sandbox-1234",
      item_name: "Example Bank",
      region: :us,
      plaid_credential: plaid_credential
    )

    assert_equal plaid_credential, item.plaid_credential
  end

  # The set below is as the request loaded it, before another admin changed it
  # during the exchange. The access token then works with no saved keys, so
  # the new Plaid item is removed instead of saved.
  test "create_plaid_item! removes the new Plaid item if its key set's keys changed meanwhile" do
    plaid_credential = create_plaid_credential
    expect_exchange_and_removal(plaid_credential)
    PlaidCredential.find(plaid_credential.id).update!(client_id: "client-replaced")

    assert_item_refused(plaid_credential)
  end

  test "create_plaid_item! removes the new Plaid item if its key set was deleted meanwhile" do
    plaid_credential = create_plaid_credential
    expect_exchange_and_removal(plaid_credential)
    PlaidCredential.find(plaid_credential.id).destroy!

    assert_item_refused(plaid_credential)
  end

  test "create_plaid_item! removes the new Plaid item if its key set moved to another family meanwhile" do
    plaid_credential = create_plaid_credential
    expect_exchange_and_removal(plaid_credential)
    PlaidCredential.where(id: plaid_credential.id).update_all(family_id: families(:empty).id)

    assert_item_refused(plaid_credential)
  end

  # Current.user below is as the request loaded it, before a transfer moved
  # the admin to another family during the exchange. The set is the member's,
  # so it stayed behind, and the item's owner check reads Current.user.
  test "create_plaid_item! removes the new Plaid item if the linking admin moved to another family meanwhile" do
    plaid_credential = create_plaid_credential(owner: users(:family_member))
    expect_exchange_and_removal(plaid_credential)
    Current.session = users(:family_admin).sessions.create!
    User.where(id: Current.user.id).update_all(family_id: families(:empty).id)

    assert_item_refused(plaid_credential)
  end

  test "create_plaid_item! removes the new Plaid item if the linking admin stopped being an admin meanwhile" do
    plaid_credential = create_plaid_credential(owner: users(:family_member))
    expect_exchange_and_removal(plaid_credential)
    Current.session = users(:family_admin).sessions.create!
    User.where(id: Current.user.id).update_all(role: "member")

    assert_item_refused(plaid_credential)
  end

  # Plaid accepts a rotated secret for an existing access token.
  test "create_plaid_item! saves the item if only its key set's secret changed meanwhile" do
    plaid_credential = create_plaid_credential
    stub_plaid_client_for(plaid_credential).expects(:exchange_public_token).returns(
      OpenStruct.new(access_token: "access-sandbox-set", item_id: "item-sandbox-set")
    )
    PlaidCredential.find(plaid_credential.id).update!(secret: "secret-rotated")

    item = @family.create_plaid_item!(public_token: "public-sandbox-1234", item_name: "Example Bank", region: :us, plaid_credential: plaid_credential)

    assert_equal plaid_credential, item.plaid_credential
  end

  # User#transfer_to_family! locks the user, then the user's sets. The item's
  # insert needs a key-share lock on its owner, so the save takes that first.
  test "create_plaid_item! locks the user before the key set, as a family transfer does" do
    plaid_credential = create_plaid_credential
    stub_plaid_client_for(plaid_credential).expects(:exchange_public_token).returns(
      OpenStruct.new(access_token: "access-sandbox-set", item_id: "item-sandbox-set")
    )
    Current.session = users(:family_admin).sessions.create!

    locks = capture_sql_queries do
      @family.create_plaid_item!(public_token: "public-sandbox-1234", item_name: "Example Bank", region: :us, plaid_credential: plaid_credential)
    end.grep(/FOR (KEY SHARE|UPDATE)/)

    assert_match(/FROM "users" WHERE "users"."id" = .* FOR KEY SHARE/, locks.first)
    assert_match(/FROM "plaid_credentials" WHERE "plaid_credentials"."id" = .* FOR UPDATE/, locks.second)
  end

  test "create_plaid_item! removes the new Plaid item if a deadlock rolls the save back" do
    plaid_credential = create_plaid_credential
    expect_exchange_and_removal(plaid_credential)
    PlaidItem.any_instance.stubs(:save!).raises(ActiveRecord::Deadlocked, "deadlock detected")

    assert_no_difference -> { PlaidItem.count } do
      assert_raises(ActiveRecord::Deadlocked) do
        @family.create_plaid_item!(public_token: "public-sandbox-1234", item_name: "Example Bank", region: :us, plaid_credential: plaid_credential)
      end
    end
  end

  test "create_plaid_item! keeps the Plaid item if a deadlock comes after the save" do
    plaid_credential = create_plaid_credential
    client = stub_plaid_client_for(plaid_credential)
    client.expects(:exchange_public_token).returns(OpenStruct.new(access_token: "access-sandbox-set", item_id: "item-sandbox-set"))
    client.expects(:remove_item).never
    PlaidItem.any_instance.stubs(:sync_later).raises(ActiveRecord::Deadlocked, "deadlock detected")

    assert_difference -> { PlaidItem.count }, 1 do
      assert_raises(ActiveRecord::Deadlocked) do
        @family.create_plaid_item!(public_token: "public-sandbox-1234", item_name: "Example Bank", region: :us, plaid_credential: plaid_credential)
      end
    end
  end

  test "create_plaid_item! without a key set records none" do
    stub_exchange

    item = @family.create_plaid_item!(public_token: "public-sandbox-1234", item_name: "Example Bank", region: :us)

    assert_nil item.plaid_credential
  end

  test "create_plaid_item! refuses a key set for another region before exchanging" do
    @family.update!(country: "FR")
    plaid_credential = create_plaid_credential(plaid_region: "eu")
    Provider::Plaid.expects(:new).never
    @provider.expects(:exchange_public_token).never

    assert_raises(ArgumentError) do
      @family.create_plaid_item!(public_token: "public-sandbox-1234", item_name: "Example Bank", region: :us, plaid_credential: plaid_credential)
    end
  end

  test "get_link_token uses the chosen key set" do
    plaid_credential = create_plaid_credential
    @provider.expects(:get_link_token).never
    stub_plaid_client_for(plaid_credential).expects(:get_link_token).returns(OpenStruct.new(link_token: "link-token-set"))

    token = @family.get_link_token(webhooks_url: "https://example.com/webhooks", redirect_url: "https://example.com/accounts", plaid_credential: plaid_credential)

    assert_equal "link-token-set", token
  end

  test "a family set lets the family connect Plaid without instance keys" do
    Provider::Registry.stubs(:plaid_provider_for_region).with(:us).returns(nil)
    assert_not @family.can_connect_plaid_us?

    create_plaid_credential
    assert @family.can_connect_plaid_us?
  end

  # A family that moves out of the EU keeps its EU set, but can't link with it.
  test "an EU set does not open Plaid EU to a family outside the EU" do
    Provider::Registry.stubs(:plaid_provider_for_region).with(:eu).returns(nil)
    @family.update!(country: "FR")
    create_plaid_credential(plaid_region: "eu")

    @family.update!(country: "US")
    assert_not @family.can_connect_plaid_eu?

    @family.update!(country: "FR")
    assert @family.can_connect_plaid_eu?
  end

  test "plaid_credentials_usable_by lists no EU sets once the family moved out of the EU" do
    @family.update!(country: "FR")
    create_plaid_credential(plaid_region: "eu")
    assert_equal 1, @family.plaid_credentials_usable_by(users(:family_admin), region: :eu).count

    @family.update!(country: "US")
    assert_empty @family.plaid_credentials_usable_by(users(:family_admin), region: :eu)
  end

  test "plaid_credentials_usable_by lists an admin's sets for the region and none for a member" do
    @family.update!(country: "FR")
    create_plaid_credential(owner: users(:family_member))
    create_plaid_credential(owner: users(:family_admin))
    create_plaid_credential(owner: users(:family_member), plaid_region: "eu")

    assert_equal 2, @family.plaid_credentials_usable_by(users(:family_admin), region: :us).count
    assert_empty @family.plaid_credentials_usable_by(users(:family_member), region: :us)
  end

  # Items have to go first: each is removed at Plaid with the keys it was
  # linked with, and a set that still has items can't be destroyed.
  test "destroying a family removes its items at Plaid with their key set, then the set" do
    family = Family.create!(name: "Departing Family")
    plaid_credential = create_plaid_credential(family: family, owner: nil)
    plaid_item = family.plaid_items.create!(
      name: "Departing Bank",
      plaid_id: "item_departing",
      access_token: "access-departing",
      plaid_credential: plaid_credential
    )
    Provider::Registry.expects(:plaid_provider_for_region).never
    stub_plaid_client_for(plaid_credential).expects(:remove_item).with("access-departing").once

    family.destroy!

    assert_not Family.exists?(family.id)
    assert_not PlaidItem.exists?(plaid_item.id)
    assert_not PlaidCredential.exists?(plaid_credential.id)
  end

  private
    def expect_exchange_and_removal(plaid_credential)
      client = stub_plaid_client_for(plaid_credential)
      client.expects(:exchange_public_token).with("public-sandbox-1234").returns(
        OpenStruct.new(access_token: "access-sandbox-set", item_id: "item-sandbox-set")
      )
      client.expects(:remove_item).with("access-sandbox-set").once
    end

    def assert_item_refused(plaid_credential)
      assert_no_difference -> { PlaidItem.count } do
        assert_raises(Family::PlaidConnectable::PlaidCredentialChangedError) do
          @family.create_plaid_item!(public_token: "public-sandbox-1234", item_name: "Example Bank", region: :us, plaid_credential: plaid_credential)
        end
      end
    end

    def stub_exchange
      @provider.expects(:exchange_public_token).returns(
        OpenStruct.new(access_token: "access-sandbox-1234", item_id: "item-sandbox-#{SecureRandom.hex(4)}")
      )
    end
end
