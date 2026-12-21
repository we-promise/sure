# frozen_string_literal: true

require "test_helper"

class PluggyItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @own_item = PluggyItem.create!(
      family: @family,
      owner: users(:family_admin),
      name: "Nubank",
      client_id: "own_client",
      client_secret: "own_secret",
      pluggy_item_id: "item-nubank"
    )
  end

  test "create with an Item ID checks it with Pluggy, saves the connection for its owner and starts a sync" do
    stub_upstream_item(clientUserId: "pluggy_#{@family.id}")

    assert_difference -> { @family.pluggy_items.count }, 1 do
      post pluggy_items_url, params: { pluggy_item: new_item_params }
    end

    item = @family.pluggy_items.find_by!(pluggy_item_id: "item-itau")
    # The accounts page opens on the new connection, where its setup shows up.
    assert_redirected_to accounts_path(anchor: ActionView::RecordIdentifier.dom_id(item))
    assert_equal users(:family_admin), item.owner
    assert_equal "client", item.client_id
  end

  test "create accepts a Meu Pluggy item, which carries no clientUserId" do
    stub_upstream_item(connector: { id: PluggyItem::MEU_PLUGGY_CONNECTOR_ID })

    assert_difference -> { @family.pluggy_items.count }, 1 do
      post pluggy_items_url, params: { pluggy_item: new_item_params }
    end
  end

  test "create names a blank connection with the default name" do
    stub_upstream_item(clientUserId: "pluggy_#{@family.id}")

    post pluggy_items_url, params: { pluggy_item: new_item_params(name: "") }

    assert_equal I18n.t("pluggy_items.default_connection_name"), @family.pluggy_items.find_by!(pluggy_item_id: "item-itau").name
  end

  test "create refuses an item another family's application created" do
    stub_upstream_item(clientUserId: "pluggy_someone-else")

    assert_no_difference -> { PluggyItem.count } do
      post pluggy_items_url, params: { pluggy_item: new_item_params }, as: :turbo_stream
    end

    assert_response :unprocessable_entity
    assert_includes response.body, %(target="pluggy-providers-panel")
    assert_includes response.body, I18n.t("pluggy_items.errors.item_not_owned")
    # The form keeps what was typed, except the secret.
    assert_includes response.body, %(value="item-itau")
    assert_includes response.body, %(value="client")
    assert_not_includes response.body, %(value="secret")
  end

  test "create tells an unknown Item ID apart from an unreachable Pluggy" do
    Provider::Pluggy.stubs(:get_item).raises(Provider::Pluggy::Error.new("Not found", :not_found))
    post pluggy_items_url, params: { pluggy_item: new_item_params }, as: :turbo_stream
    assert_includes response.body, I18n.t("pluggy_items.errors.item_not_found")

    Provider::Pluggy.stubs(:get_item).raises(Provider::Pluggy::Error.new("Pluggy request failed (502)", :fetch_failed))
    post pluggy_items_url, params: { pluggy_item: new_item_params }, as: :turbo_stream
    assert_includes response.body, I18n.t("pluggy_items.errors.pluggy_unreachable")

    Provider::Pluggy.stubs(:get_item).raises(Provider::Pluggy::AuthenticationError.new("Invalid credentials", :unauthorized))
    post pluggy_items_url, params: { pluggy_item: new_item_params }, as: :turbo_stream
    assert_includes response.body, I18n.t("pluggy_items.errors.invalid_credentials")

    Provider::Pluggy.stubs(:get_item).raises(Provider::Pluggy::AuthenticationError.new("expired", :client_secret_expired))
    post pluggy_items_url, params: { pluggy_item: new_item_params }, as: :turbo_stream
    assert_includes response.body, ERB::Util.html_escape(I18n.t("pluggy_items.errors.client_secret_expired"))
  end

  test "create requires an Item ID and refuses one already connected" do
    Provider::Pluggy.expects(:get_item).never

    post pluggy_items_url, params: { pluggy_item: new_item_params(pluggy_item_id: "") }, as: :turbo_stream
    assert_includes response.body, I18n.t("pluggy_items.errors.item_id_required")

    post pluggy_items_url, params: { pluggy_item: new_item_params(pluggy_item_id: " item-nubank ") }, as: :turbo_stream
    assert_includes response.body, I18n.t("pluggy_items.errors.item_already_connected")
  end

  test "create copies the credentials from one of the user's own connections" do
    stub_upstream_item(clientUserId: "pluggy_#{@family.id}")

    post pluggy_items_url, params: {
      pluggy_item: { name: "Itaú", pluggy_item_id: "item-itau", credentials_from: @own_item.id }
    }

    item = @family.pluggy_items.find_by!(pluggy_item_id: "item-itau")
    assert_equal "own_client", item.client_id
    assert_equal "own_secret", item.client_secret
  end

  test "a form sent back with an error keeps the connection the credentials come from" do
    Provider::Pluggy.stubs(:get_item).raises(Provider::Pluggy::Error.new("Not found", :not_found))

    post pluggy_items_url, params: {
      pluggy_item: { name: "Itaú", pluggy_item_id: "item-typo", credentials_from: @own_item.id }
    }, as: :turbo_stream

    assert_includes response.body, I18n.t("pluggy_items.errors.item_not_found")
    assert_select "select[name='pluggy_item[credentials_from]'] option[selected][value='#{@own_item.id}']"
    assert_not_includes response.body, "own_secret"
  end

  test "create does not copy the credentials of a connection someone else owns" do
    @own_item.update!(owner: users(:family_member))
    Provider::Pluggy.expects(:get_item).never

    assert_no_difference -> { PluggyItem.count } do
      post pluggy_items_url, params: {
        pluggy_item: { name: "Itaú", pluggy_item_id: "item-itau", credentials_from: @own_item.id }
      }, as: :turbo_stream
    end

    assert_includes response.body, I18n.t("pluggy_items.errors.credentials_required")
  end

  test "update with blank credentials keeps the stored ones and does not call Pluggy for a rename" do
    Provider::Pluggy.expects(:get_item).never

    patch pluggy_item_url(@own_item), params: { pluggy_item: { name: "Nubank PF", client_id: "", client_secret: "" } }, as: :turbo_stream

    assert_turbo_stream action: "replace", target: "pluggy-providers-panel"
    @own_item.reload
    assert_equal "Nubank PF", @own_item.name
    assert_equal "own_client", @own_item.client_id
    assert_equal "own_secret", @own_item.client_secret
  end

  test "a new Item ID forgets the connector read for the old one" do
    @own_item.update!(raw_institution_payload: { "id" => 201, "name" => "Nubank" })
    assert @own_item.reconnectable?
    stub_upstream_item(clientUserId: "pluggy_#{@family.id}")

    patch pluggy_item_url(@own_item), params: { pluggy_item: { pluggy_item_id: "item-renewed" } }, as: :turbo_stream

    @own_item.reload
    assert_equal "item-renewed", @own_item.pluggy_item_id
    assert_nil @own_item.raw_institution_payload
    assert_not @own_item.reconnectable?
  end

  test "a new Item ID is checked with Pluggy before it is saved" do
    stub_upstream_item(clientUserId: "pluggy_someone-else")

    patch pluggy_item_url(@own_item), params: { pluggy_item: { pluggy_item_id: "item-renewed" } }, as: :turbo_stream

    assert_includes response.body, I18n.t("pluggy_items.errors.item_not_owned")
    assert_equal "item-nubank", @own_item.reload.pluggy_item_id
  end

  test "a new Item ID is refused while the connection is syncing" do
    @own_item.syncs.create!(status: "syncing")
    Provider::Pluggy.expects(:get_item).never

    patch pluggy_item_url(@own_item), params: { pluggy_item: { pluggy_item_id: "item-outro" } }, as: :turbo_stream

    assert_includes response.body, I18n.t("pluggy_items.errors.item_syncing")
    assert_equal "item-nubank", @own_item.reload.pluggy_item_id
  end

  test "credentials of another application stay on the connection they were typed for" do
    sibling = PluggyItem.create!(family: @family, owner: users(:family_admin), name: "Itaú",
                                 client_id: "own_client", client_secret: "own_secret", pluggy_item_id: "item-itau")
    stub_upstream_item(clientUserId: "pluggy_#{@family.id}")

    patch pluggy_item_url(@own_item), params: { pluggy_item: { client_id: "new_client", client_secret: "new_secret" } }, as: :turbo_stream

    assert_equal "new_client", @own_item.reload.client_id
    assert_equal %w[own_client own_secret], sibling.reload.values_at(:client_id, :client_secret)
  end

  test "a new secret goes to the owner's other connections on the same application, and nowhere else" do
    sibling = PluggyItem.create!(family: @family, owner: users(:family_admin), name: "Itaú",
                                 client_id: "own_client", client_secret: "own_secret", pluggy_item_id: "item-itau")
    other_app = PluggyItem.create!(family: @family, owner: users(:family_admin), name: "Inter",
                                   client_id: "other_client", client_secret: "other_secret", pluggy_item_id: "item-inter")
    someone_else = PluggyItem.create!(family: @family, owner: users(:family_member), name: "BB",
                                      client_id: "own_client", client_secret: "own_secret", pluggy_item_id: "item-bb")
    stub_upstream_item(clientUserId: "pluggy_#{@family.id}")

    patch pluggy_item_url(@own_item), params: { pluggy_item: { client_secret: "rotated_secret" } }, as: :turbo_stream

    assert_equal "rotated_secret", @own_item.reload.client_secret
    assert_equal "rotated_secret", sibling.reload.client_secret
    assert_equal "other_secret", other_app.reload.client_secret
    assert_equal "own_secret", someone_else.reload.client_secret
  end

  test "destroy keeps the connection and its account links while Pluggy cannot be reached" do
    @own_item.update!(raw_institution_payload: { "id" => 201 })
    pluggy_account = @own_item.pluggy_accounts.create!(account_id: "acc-1", name: "Conta", currency: "BRL", account_type: "BANK")
    pluggy_account.ensure_account_provider!(accounts(:depository))
    Provider::Pluggy.expects(:delete_item).raises(Provider::Pluggy::Error.new("busy", :rate_limited))

    assert_no_difference [ "PluggyItem.count", "AccountProvider.count" ] do
      delete pluggy_item_url(@own_item)
    end

    assert_redirected_to accounts_path
    assert_equal I18n.t("pluggy_items.destroy.pluggy_unreachable"), flash[:alert]
    assert_not @own_item.reload.scheduled_for_deletion
  end

  test "destroy keeps a connection given another Item ID while Pluggy was deleting its item" do
    @own_item.update!(raw_institution_payload: { "id" => 201 })
    pluggy_account = @own_item.pluggy_accounts.create!(account_id: "acc-1", name: "Conta", currency: "BRL", account_type: "BANK")
    pluggy_account.ensure_account_provider!(accounts(:depository))
    Provider::Pluggy.expects(:delete_item).with { PluggyItem.where(id: @own_item.id).update_all(pluggy_item_id: "item-outro") }.returns(true)

    assert_no_difference "AccountProvider.count" do
      delete pluggy_item_url(@own_item)
    end

    assert_equal I18n.t("pluggy_items.destroy.item_changed"), flash[:alert]
    assert_not @own_item.reload.scheduled_for_deletion
  end

  test "a new secret reaches a connection added with the old one while Pluggy was answering" do
    added = nil
    Provider::Pluggy.stubs(:get_item).with do
      added ||= PluggyItem.create!(family: @family, owner: users(:family_admin), name: "Itaú",
                                   client_id: "own_client", client_secret: "own_secret", pluggy_item_id: "item-itau")
    end.returns({ id: "item-nubank", connector: { id: 201 }, clientUserId: "pluggy_#{@family.id}" }.with_indifferent_access)

    patch pluggy_item_url(@own_item), params: { pluggy_item: { client_secret: "rotated_secret" } }, as: :turbo_stream

    assert_equal "rotated_secret", @own_item.reload.client_secret
    assert_equal "rotated_secret", added.reload.client_secret
  end

  test "destroy deletes the item at Pluggy, then unlinks and removes the connection" do
    @own_item.update!(raw_institution_payload: { "id" => 201 })
    pluggy_account = @own_item.pluggy_accounts.create!(account_id: "acc-1", name: "Conta", currency: "BRL", account_type: "BANK")
    pluggy_account.ensure_account_provider!(accounts(:depository))
    Provider::Pluggy.expects(:delete_item).with(item_id: "item-nubank", client_id: "own_client", client_secret: "own_secret").returns(true)

    assert_difference "AccountProvider.count", -1 do
      delete pluggy_item_url(@own_item)
    end

    assert_redirected_to accounts_path
    assert @own_item.reload.scheduled_for_deletion
  end

  test "connect_token creates a widget token with the posted credentials" do
    Provider::Pluggy.expects(:connect_token)
      .with(has_entries(client_id: "client", client_secret: "secret", client_user_id: "pluggy_#{@family.id}"))
      .returns("connect-token")

    post connect_token_pluggy_items_url, params: { pluggy_item: { client_id: "client", client_secret: "secret" } }, as: :json

    assert_response :success
    assert_equal "connect-token", response.parsed_body["access_token"]
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "connect_token can use the credentials of one of the user's own connections" do
    Provider::Pluggy.expects(:connect_token).with(has_entries(client_id: "own_client", client_secret: "own_secret")).returns("connect-token")

    post connect_token_pluggy_items_url, params: { pluggy_item: { credentials_from: @own_item.id } }, as: :json

    assert_response :success
  end

  test "connect_token without credentials, or with ones Pluggy rejects, answers with a message" do
    post connect_token_pluggy_items_url, params: { pluggy_item: { client_id: "" } }, as: :json
    assert_response :unprocessable_entity
    assert_equal I18n.t("pluggy_items.connect_token.credentials_required"), response.parsed_body["error"]

    Provider::Pluggy.stubs(:connect_token).raises(Provider::Pluggy::AuthenticationError.new("Invalid credentials", :unauthorized))
    post connect_token_pluggy_items_url, params: { pluggy_item: { client_id: "c", client_secret: "s" } }, as: :json
    assert_response :unprocessable_entity
    assert_equal I18n.t("pluggy_items.connect_token.failed"), response.parsed_body["error"]
  end

  test "connect_token for a reconnect opens the widget on that connection's own item" do
    Provider::Pluggy.expects(:connect_token)
      .with(has_entries(client_id: "own_client", client_secret: "own_secret", item_id: "item-nubank"))
      .returns("connect-token")

    post connect_token_pluggy_items_url, params: { pluggy_item: { reconnect: @own_item.id, client_id: "other", client_secret: "other" } }, as: :json

    assert_response :success
  end

  test "connect_token will not reconnect another family's connection" do
    other = PluggyItem.create!(family: families(:empty), name: "Alheio", client_id: "c", client_secret: "s", pluggy_item_id: "item-alheio")
    Provider::Pluggy.expects(:connect_token).never

    post connect_token_pluggy_items_url, params: { pluggy_item: { reconnect: other.id } }, as: :json

    assert_response :unprocessable_entity
  end

  test "an Item ID another request connected after the check is refused when saving" do
    PluggyItem.any_instance.stubs(:upstream_item_problem).returns(nil)

    assert_no_difference -> { PluggyItem.count } do
      post pluggy_items_url, params: { pluggy_item: { name: "Outra", client_id: "c", client_secret: "s", pluggy_item_id: @own_item.pluggy_item_id } }, as: :turbo_stream
    end
    assert_includes response.body, I18n.t("pluggy_items.errors.item_already_connected")

    other = PluggyItem.create!(family: @family, owner: users(:family_admin), name: "Itaú",
                               client_id: "own_client", client_secret: "own_secret", pluggy_item_id: "item-itau")
    patch pluggy_item_url(other), params: { pluggy_item: { pluggy_item_id: @own_item.pluggy_item_id } }, as: :turbo_stream
    assert_includes response.body, I18n.t("pluggy_items.errors.item_already_connected")
    assert_equal "item-itau", other.reload.pluggy_item_id
  end

  test "an edit that leaves the Item ID alone is saved even where two connections already share it" do
    twin = PluggyItem.create!(family: @family, owner: users(:family_admin), name: "Gêmea",
                              client_id: "own_client", client_secret: "own_secret", pluggy_item_id: @own_item.pluggy_item_id)

    patch pluggy_item_url(twin), params: { pluggy_item: { name: "Outro nome" } }, as: :turbo_stream

    assert_equal "Outro nome", twin.reload.name
  end

  test "a connect token Pluggy refuses is captured for support" do
    Provider::Pluggy.stubs(:connect_token).raises(Provider::Pluggy::Error.new("Too many requests", :rate_limited))

    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy", family: @family, level: "warn").count }, +1 do
      post connect_token_pluggy_items_url, params: { pluggy_item: { client_id: "c", client_secret: "s" } }, as: :json
    end

    assert_response :unprocessable_entity
  end

  test "a non-admin cannot create a connect token" do
    sign_in users(:family_member)
    Provider::Pluggy.expects(:connect_token).never

    post connect_token_pluggy_items_url, params: { pluggy_item: { client_id: "c", client_secret: "s" } }

    assert_response :redirect
  end

  test "set up accounts lists the connection's accounts that are not linked yet" do
    @own_item.pluggy_accounts.create!(account_id: "reserved-res-1", name: "Cofrinho da virada", account_type: "BANK", currency: "BRL", current_balance: 50)

    get setup_accounts_pluggy_item_url(@own_item)

    assert_response :success
    assert_includes response.body, "Cofrinho da virada"
  end

  test "completing the setup creates the account, as savings for money a bank sets aside" do
    cofrinho = @own_item.pluggy_accounts.create!(account_id: "reserved-res-1", name: "Nubank · Cofrinho da virada", account_type: "BANK", currency: "BRL",
                                                 current_balance: 50, raw_payload: { "type" => "BANK", "subtype" => "RESERVED_BALANCE" })
    Provider::Pluggy.stubs(:get_accounts).returns([])

    get setup_accounts_pluggy_item_url(@own_item)
    assert_response :success
    assert_includes response.body, "Nubank · Cofrinho da virada"

    assert_difference "Account.count", 1 do
      post complete_account_setup_pluggy_item_url(@own_item),
           params: { account_types: { cofrinho.id => "Depository" }, account_subtypes: { cofrinho.id => "savings" } }
    end

    account = cofrinho.reload.account
    assert_equal [ "Nubank · Cofrinho da virada", "Depository", "savings", 50 ], [ account.name, account.accountable_type, account.accountable.subtype, account.balance ]
    assert_not @own_item.reload.pluggy_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).exists?
  end

  test "select accounts sends a new account to the Pluggy panel in Bank sync" do
    PluggyItem.create!(family: @family, name: "Itaú", client_id: "c", client_secret: "s", pluggy_item_id: "item-itau")

    get select_accounts_pluggy_items_url, params: { accountable_type: "Depository" }, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_select "turbo-frame#modal a[href=?][data-turbo=false]", settings_providers_path(pluggy: 1)
    assert_includes response.body, I18n.t("pluggy_items.connect_in_settings.heading")
    assert_select "turbo-frame#modal", 1
    assert_select "turbo-frame#modal div.bg-warning\\/10"
  end

  test "select accounts outside the modal redirects to the Pluggy panel" do
    get select_accounts_pluggy_items_url, params: { accountable_type: "Depository" }

    assert_redirected_to settings_providers_path(pluggy: 1)
  end

  test "Bank sync opens the Pluggy panel when the link asks for it" do
    get settings_providers_url(pluggy: 1)

    assert_response :success
    assert_select "details#pluggy-connection[data-controller=auto-open][data-auto-open-param-value=pluggy]"
  end

  test "the add-account menu offers Pluggy once, however many banks are connected" do
    Family.any_instance.stubs(:can_connect_pluggy?).returns(true)
    PluggyItem.create!(family: @family, name: "Itaú", client_id: "c", client_secret: "s", pluggy_item_id: "item-itau")

    get new_depository_url(step: "method_select")

    assert_response :success
    assert_select "a[href*=?]", "pluggy_items/select_accounts", count: 1
    assert_select "a[href*=?]", "pluggy_item_id", count: 0
  end

  test "linking an existing account offers each Pluggy connection" do
    Family.any_instance.stubs(:can_connect_pluggy?).returns(true)
    itau = PluggyItem.create!(family: @family, name: "Itaú", client_id: "c", client_secret: "s", pluggy_item_id: "item-itau")
    account = @family.accounts.create!(name: "Manual", balance: 0, currency: "BRL", accountable: Depository.new, owner: users(:family_admin))

    get select_provider_account_url(account)

    assert_response :success
    [ @own_item, itau ].each do |item|
      assert_select "a[href=?]", select_existing_account_pluggy_items_path(account_id: account.id, pluggy_item_id: item.id)
    end
  end

  test "an investment account links to the synthesized investment container, and only to it" do
    container = @own_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@own_item.id}", name: "Investments", account_type: "investment", currency: "BRL",
                                                  raw_payload: { "id" => "synthetic-investment-#{@own_item.id}", "name" => "Investments", "type" => "investment", "currencyCode" => "BRL", "balance" => 0 })
    investment = @family.accounts.create!(name: "Investimentos", balance: 0, currency: "BRL", accountable: Investment.new, owner: users(:family_admin))
    Provider::Pluggy.stubs(:get_accounts).returns([ { "id" => "acc-nu", "name" => "Conta Nubank", "type" => "BANK", "currencyCode" => "BRL", "balance" => 10 } ])

    post link_existing_account_pluggy_items_url, params: { pluggy_item_id: @own_item.id, account_id: investment.id, pluggy_account_id: "acc-nu" }
    assert_nil investment.reload.account_providers.first, "a bank account is not an investment"

    post link_existing_account_pluggy_items_url, params: { pluggy_item_id: @own_item.id, account_id: investment.id, pluggy_account_id: container.account_id }
    assert_equal container, investment.reload.account_providers.first&.provider
  end

  test "link accounts links the chosen connection's account, not the newest connection's" do
    newer = PluggyItem.create!(family: @family, name: "Itaú", client_id: "c", client_secret: "s", pluggy_item_id: "item-itau")
    Provider::Pluggy.expects(:get_accounts)
      .with(has_entries(item_id: "item-nubank"))
      .returns([ { "id" => "acc-nu", "name" => "Conta Nubank", "type" => "BANK", "currencyCode" => "BRL", "balance" => 10 } ])

    assert_difference "AccountProvider.count", 1 do
      post link_accounts_pluggy_items_url, params: {
        pluggy_item_id: @own_item.id,
        account_ids: [ "acc-nu" ],
        accountable_type: "Depository"
      }
    end

    assert_redirected_to accounts_path
    assert_equal 1, @own_item.pluggy_accounts.where(account_id: "acc-nu").count
    assert_equal 0, newer.pluggy_accounts.count
    # Read here before any sync, it is still named as a sync would name it.
    assert_equal "Nubank · Account", @own_item.pluggy_accounts.find_by!(account_id: "acc-nu").name
  end

  private

    def new_item_params(**overrides)
      { name: "Itaú", client_id: "client", client_secret: "secret", pluggy_item_id: "item-itau" }.merge(overrides)
    end

    def stub_upstream_item(**attributes)
      Provider::Pluggy.stubs(:get_item).returns({ id: "item-itau", connector: { id: 201 } }.merge(attributes).with_indifferent_access)
    end
end
