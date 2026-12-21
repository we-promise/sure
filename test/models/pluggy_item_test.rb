require "test_helper"

class PluggyItemTest < ActiveSupport::TestCase
  test "credentials_configured? requires both secrets" do
    item = PluggyItem.new(family: families(:dylan_family), name: "x")
    refute item.credentials_configured?
    item.client_id = "c"
    item.client_secret = "s"
    assert item.credentials_configured?
  end

  test "only a connection whose connector is known and not Meu Pluggy can be reconnected" do
    item = pluggy_items(:one)

    item.raw_institution_payload = nil
    assert_not item.reconnectable?
    item.raw_institution_payload = { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID }
    assert_not item.reconnectable?
    item.raw_institution_payload = { "id" => 201, "name" => "Itaú" }
    assert item.reconnectable?
  end

  test "destroying a connection the widget created deletes its item at Pluggy" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => 201, "name" => "Itaú" })
    Provider::Pluggy.expects(:delete_item).with(item_id: "item-1", client_id: "test_client", client_secret: "test_secret").returns(true)

    item.destroy!
  end

  test "destroying a Meu Pluggy connection, or one never imported, leaves its item at Pluggy" do
    Provider::Pluggy.expects(:delete_item).never

    meu_pluggy = pluggy_items(:one)
    meu_pluggy.update!(raw_institution_payload: { "id" => PluggyItem::MEU_PLUGGY_CONNECTOR_ID })
    meu_pluggy.destroy!

    PluggyItem.create!(family: families(:dylan_family), name: "Novo", client_id: "c", client_secret: "s", pluggy_item_id: "item-new").destroy!
  end

  test "deleting the item at Pluggy answers false while Pluggy cannot be reached" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => 201 })
    [ Provider::Pluggy::Error.new("busy", :rate_limited), Provider::Pluggy::Error.new("502", :fetch_failed), SocketError.new("offline") ].each do |error|
      Provider::Pluggy.expects(:delete_item).raises(error)
      DebugLogEntry.expects(:capture).with { |attributes| attributes[:provider_key] == "pluggy" && attributes[:metadata][:transient] }

      assert_not item.delete_upstream_item
    end
  end

  test "deleting the item at Pluggy answers true when it is already gone" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => 201 })
    Provider::Pluggy.expects(:delete_item).raises(Provider::Pluggy::Error.new("gone", :not_found))

    assert item.delete_upstream_item
  end

  test "a connection deleted with its family goes even when Pluggy cannot be reached" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => 201 })
    Provider::Pluggy.expects(:delete_item).raises(SocketError.new("offline"))

    item.destroy!

    assert_not PluggyItem.exists?(item.id)
  end

  test "a connection is destroyed when Pluggy refuses its delete for good" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: { "id" => 201 })
    Provider::Pluggy.expects(:delete_item).raises(Provider::Pluggy::AuthenticationError.new("no", :unauthorized))
    DebugLogEntry.expects(:capture).with { |attributes| attributes[:provider_key] == "pluggy" && attributes[:level] == "warn" }

    item.destroy!

    assert_not PluggyItem.exists?(item.id)
  end

  test "an Item ID edit clears a connector an import saved after the edit loaded the connection" do
    item = pluggy_items(:one)
    item.update!(raw_institution_payload: nil)
    editing = PluggyItem.find(item.id)
    item.update!(raw_institution_payload: { "id" => 201 })

    editing.update!(pluggy_item_id: "item-new")

    assert_nil item.reload.raw_institution_payload
    assert_not item.reconnectable?
  end

  test "an investment account is processed after the connection's bank accounts" do
    item = pluggy_items(:one)
    family = item.family
    link = ->(account_id, account_type, accountable) do
      pluggy_account = item.pluggy_accounts.create!(account_id: account_id, name: account_id, account_type: account_type, currency: "BRL")
      AccountProvider.create!(account: family.accounts.create!(name: account_id, balance: 0, currency: "BRL", accountable: accountable), provider: pluggy_account)
      pluggy_account
    end
    container = link.call("inv-1", "INVESTMENT", Investment.new)
    checking = link.call("acc-1", "BANK", Depository.new)
    processed = []
    PluggyAccount::Processor.stubs(:new).with { |pluggy_account| processed << pluggy_account.id }.returns(stub(process: {}))

    item.process_accounts

    assert_operator processed.index(checking.id), :<, processed.index(container.id)
  end

  test "client_user_id is stable and family-scoped" do
    item = pluggy_items(:one)
    assert_equal "pluggy_#{item.family_id}", item.client_user_id
  end

  test "pluggy_provider delegates get_accounts with credentials" do
    item = pluggy_items(:one)
    Provider::Pluggy.expects(:get_accounts).with(item_id: "item-1", client_id: "test_client", client_secret: "test_secret", type: nil).returns([ { "id" => "a1" } ])
    assert_equal [ { "id" => "a1" } ], item.pluggy_provider.get_accounts
  end

  test "pluggy_provider delegates connect_token with clientUserId" do
    item = pluggy_items(:one)
    Provider::Pluggy.expects(:connect_token).with(
      client_id: "test_client", client_secret: "test_secret",
      client_user_id: item.client_user_id,
      redirect_url: item.redirect_url
    ).returns("tok")
    assert_equal "tok", item.pluggy_provider.connect_token(client_user_id: item.client_user_id, redirect_url: item.redirect_url)
  end

  test "owns_upstream_item? accepts items minted for this family's client user" do
    item = pluggy_items(:one)
    assert item.owns_upstream_item?({ clientUserId: item.client_user_id, connector: { id: 201 } }.with_indifferent_access)
    refute item.owns_upstream_item?({ clientUserId: "pluggy_other-family", connector: { id: 201 } }.with_indifferent_access)
  end

  test "owns_upstream_item? accepts Meu Pluggy items, which carry no clientUserId" do
    item = pluggy_items(:one)
    assert item.owns_upstream_item?({ clientUserId: nil, connector: { id: PluggyItem::MEU_PLUGGY_CONNECTOR_ID } }.with_indifferent_access)
    refute item.owns_upstream_item?({ clientUserId: nil, connector: { id: 201 } }.with_indifferent_access)
    refute item.owns_upstream_item?({ clientUserId: "pluggy_other-family", connector: { id: PluggyItem::MEU_PLUGGY_CONNECTOR_ID } }.with_indifferent_access)
  end

  test "pluggy_item_id is stripped of surrounding whitespace" do
    item = PluggyItem.new(pluggy_item_id: "  9db90e16-793b  \n")
    assert_equal "9db90e16-793b", item.pluggy_item_id
    assert_nil PluggyItem.new(pluggy_item_id: "   ").pluggy_item_id
  end

  test "a default-named connection takes its bank's name, whoever added it" do
    item = pluggy_items(:one)
    item.update!(name: I18n.t("pluggy_items.default_connection_name", locale: :"pt-BR"), owner: users(:family_admin), institution_name: "Itaú")

    item.name_after_institution!

    assert_equal "Itaú", item.reload.name
  end

  test "a connection without an owner takes only its bank's name" do
    item = pluggy_items(:one)
    item.update_columns(name: I18n.t("pluggy_items.provider_panel.default_connection_name"), owner_id: nil, institution_name: "Nubank")

    item.name_after_institution!

    assert_equal "Nubank", item.reload.name
  end

  test "a name the user typed is kept" do
    item = pluggy_items(:one)
    item.update!(name: "Conta da casa", institution_name: "Itaú")

    item.name_after_institution!

    assert_equal "Conta da casa", item.reload.name
  end

  test "a consent ending within 14 days, or a bank not updated for 3 days, warns without blocking" do
    travel_to Time.zone.parse("2026-12-09 12:00") do
      item = pluggy_items(:one)
      assert_nil item.connection_warning

      item.consent_expires_at = Time.zone.parse("2026-12-19 12:00")
      assert_equal({ code: :consent_expiring, date: Date.new(2026, 12, 19), count: 10 }, item.connection_warning)

      item.consent_expires_at = 30.days.from_now
      item.upstream_updated_at = 4.days.ago
      assert_equal({ code: :upstream_stale, count: 4 }, item.connection_warning)

      item.upstream_updated_at = 2.days.ago
      assert_nil item.connection_warning

      # An ended consent is requires_update's, which takes precedence.
      item.assign_attributes(status: :requires_update, consent_expires_at: 1.day.ago, upstream_updated_at: 10.days.ago)
      assert_nil item.connection_warning
    end
  end

  test "an account sync that cannot be scheduled is captured and the others go on" do
    item = pluggy_items(:one)
    account = accounts(:depository)
    AccountProvider.create!(account: account, provider: item.pluggy_accounts.first)
    Account.any_instance.stubs(:sync_later).raises(StandardError, "queue down")

    results = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy", level: "error", account: account).count }, +1 do
      results = item.reload.schedule_account_syncs
    end
    assert_equal [ { account_id: account.id, success: false, error: "queue down" } ], results
  end
end
