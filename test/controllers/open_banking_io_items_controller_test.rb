# frozen_string_literal: true

require "test_helper"

class OpenBankingIoItemsControllerTest < ActionDispatch::IntegrationTest
  include ProviderItemsControllerTests, OpenBankingIoConnection

  setup do
    OpenBankingIoItem.any_instance.stubs(:sync_later)
  end

  test "connects with the credentials file" do
    sign_in users(:family_admin)

    assert_difference "OpenBankingIoItem.count", 1 do
      post open_banking_io_items_path, params: { open_banking_io_item: { name: "", sync_start_date: "2026-01-01", credentials_file: upload(credentials_json) } }
    end

    item = families(:dylan_family).open_banking_io_items.sole
    assert_redirected_to accounts_path
    assert_equal [ "open-banking.io", Date.new(2026, 1, 1), "test-api-key", PRIVATE_KEY_BASE64 ],
                 [ item.name, item.sync_start_date, item.api_key, item.private_key ]
  end

  test "stores a post-quantum key, alone or beside the old one, and a new file replaces both" do
    Provider::OpenBankingIo::EnvelopeV3.stubs(:new).returns(stub)
    sign_in users(:family_admin)

    post open_banking_io_items_path, params: { open_banking_io_item: { credentials_file: upload({ apiKey: "test-api-key", encryptionKeyV3: v3_key, user: "customer-1" }.to_json) } }
    item = families(:dylan_family).open_banking_io_items.sole
    assert_equal [ nil, v3_key, "customer-1", true ], [ item.private_key, item.private_key_v3, item.key_user, item.credentials_configured? ]

    patch open_banking_io_item_path(item), params: { open_banking_io_item: { credentials_file: upload(credentials_json(encryptionKeyV3: v3_key, user: "customer-1")) } }
    assert_equal [ PRIVATE_KEY_BASE64, v3_key, "customer-1" ], item.reload.then { |stored| [ stored.private_key, stored.private_key_v3, stored.key_user ] }

    patch open_banking_io_item_path(item), params: { open_banking_io_item: { credentials_file: upload(credentials_json) } }
    assert_equal [ PRIVATE_KEY_BASE64, nil, nil ], item.reload.then { |stored| [ stored.private_key, stored.private_key_v3, stored.key_user ] }
  end

  test "reads the accounts of a post-quantum key's user, and of no other" do
    skip_without_ml_kem
    sign_in users(:family_admin)
    stub_request(:get, "https://open-banking.io/api/accounts").to_return_json(body: [ v3_account ])

    post open_banking_io_items_path, params: { open_banking_io_item: { credentials_file: upload({ apiKey: "test-api-key", encryptionKeyV3: v3_key, user: "customer-1" }.to_json) } }
    item = families(:dylan_family).open_banking_io_items.sole
    get setup_accounts_open_banking_io_item_path(item)
    assert_includes response.body, "Test Bank · #{V3_IBAN} · EUR"

    item.update!(key_user: "customer-2")
    get setup_accounts_open_banking_io_item_path(item)
    assert_includes CGI.unescapeHTML(response.body), I18n.t("provider_items.provider_errors.unauthorized")
  end

  test "a post-quantum key this installation cannot read says what is needed" do
    sign_in users(:family_admin)
    OpenSSL::PKey.stubs(:read).raises(OpenSSL::PKey::PKeyError)

    assert_no_difference "OpenBankingIoItem.count" do
      post open_banking_io_items_path, params: { open_banking_io_item: { credentials_file: upload({ apiKey: "test-api-key", encryptionKeyV3: v3_key }.to_json) } },
                                       headers: { "Turbo-Frame" => "open_banking_io-providers-panel" }
    end
    assert_includes CGI.unescapeHTML(response.body), "This file has a post-quantum key, which needs OpenSSL 3.5 or newer where Sure runs."
  end

  test "a file that is not complete and from open-banking.io connects nothing" do
    sign_in users(:family_admin)
    file = JSON.parse(credentials_json)

    [ "", "not json", "null", "[]", "{}", file.except("apiKey").to_json, file.except("encryptionKey").to_json, file.merge("encryptionKey" => "text").to_json,
      file.merge("encryptionKey" => { "privateKey" => "bad" }).to_json, file.merge("encryptionKeyV3" => "obv3_sk_bad").to_json,
      file.merge("encryptionKeyV3" => {}).to_json, file.merge("user" => 1).to_json,
      credentials_json.b.sub("test-api-key".b, "\xFF".b),
      { padding: "x" * 70_000 }.merge(file).to_json ].each do |json|
      assert_no_difference "OpenBankingIoItem.count", json do
        post open_banking_io_items_path, params: { open_banking_io_item: { name: "Mine", credentials_file: upload(json) } }, headers: { "Turbo-Frame" => "open_banking_io-providers-panel" }
      end
      assert_includes CGI.unescapeHTML(response.body), I18n.t("open_banking_io_items.errors.invalid_credentials"), json
      assert_not_includes response.body, PRIVATE_KEY_BASE64
    end
  end

  test "renaming keeps the credentials, and a new file replaces them and syncs again" do
    sign_in users(:family_admin)
    provider_item.update!(status: :requires_update)

    OpenBankingIoItem.any_instance.expects(:sync_later).never
    patch open_banking_io_item_path(provider_item), params: { open_banking_io_item: { name: "Renamed" } }
    assert_equal [ "Renamed", "test-api-key", true ], provider_item.reload.then { |item| [ item.name, item.api_key, item.requires_update? ] }

    OpenBankingIoItem.any_instance.expects(:sync_later).once
    patch open_banking_io_item_path(provider_item), params: { open_banking_io_item: { credentials_file: upload(credentials_json(apiKey: "new-api-key")) } }
    assert_equal [ "new-api-key", true ], provider_item.reload.then { |item| [ item.api_key, item.good? ] }
  end

  test "the stored credentials stay off the settings page" do
    sign_in users(:family_admin)
    provider_item
    get connect_form_settings_providers_path(provider_key: "open_banking_io")

    assert_response :success
    assert_includes response.body, provider_item.name
    assert_not_includes response.body, "test-api-key"
    assert_not_includes response.body, PRIVATE_KEY_BASE64
  end

  test "the card asks for new credentials when the old ones were rejected" do
    sign_in users(:family_admin)
    provider_item.update!(status: :requires_update)

    get accounts_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(provider_item)}" do
      assert_select "a[href=?]", settings_providers_path, text: /Update credentials/
    end
    assert_includes response.body, "Needs new credentials"
  end

  test "setup says so when the private key does not open the data" do
    sign_in users(:family_admin)
    stub_request(:get, "https://open-banking.io/api/accounts")
      .to_return_json(body: [ { id: "a1", enc: seal({}, key: OpenSSL::PKey::EC.generate("prime256v1")) } ])

    get setup_accounts_open_banking_io_item_path(provider_item)

    assert_includes CGI.unescapeHTML(response.body), I18n.t("provider_items.provider_errors.unauthorized")
    assert_not_includes response.body, "Account kit-1"
  end

  test "credentials posted as text stay out of the log, and are refused without encryption at rest" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    assert_equal "[FILTERED]", filter.filter(open_banking_io_item: { credentials_file: credentials_json })[:open_banking_io_item][:credentials_file]

    sign_in users(:family_admin)
    provider_item
    OpenBankingIoItem.stubs(:encryption_ready?).returns(false)
    assert_no_difference "OpenBankingIoItem.count" do
      post open_banking_io_items_path, params: { open_banking_io_item: { credentials_file: upload(credentials_json) } }, headers: { "Turbo-Frame" => "open_banking_io-providers-panel" }
    end
    assert_includes CGI.unescapeHTML(response.body), I18n.t("open_banking_io_items.errors.encryption_unavailable")
    only_v3 = families(:dylan_family).open_banking_io_items.new(name: "Mine", api_key: "test-api-key", private_key_v3: "key")
    assert_equal [ I18n.t("open_banking_io_items.errors.encryption_unavailable") ], only_v3.tap(&:validate).errors.full_messages

    patch open_banking_io_item_path(provider_item), params: { open_banking_io_item: { name: "Renamed" } }
    assert_equal "Renamed", provider_item.reload.name
  end

  test "setup lists each account with its bank, number and suggested type" do
    sign_in users(:family_admin)
    Provider::OpenBankingIo.any_instance.stubs(:get_accounts).returns([ open_banking_io_account_data("a1", type: "CARD") ])

    get setup_accounts_open_banking_io_item_path(provider_item)

    assert_response :success
    assert_includes response.body, "Test Bank · IBAN-a1 · DKK"
    assert_select "input[name='account_types[#{provider_item.open_banking_io_accounts.find_by!(account_id: "a1").id}]'][value=CreditCard]"
  end

  private
    def provider_item
      @provider_item ||= create_open_banking_io_item.tap do |item|
        item.open_banking_io_accounts.find_or_initialize_by(account_id: "kit-1").upsert_open_banking_io_snapshot!(open_banking_io_account_data("kit-1"))
      end
    end

    def upload(content)
      Rack::Test::UploadedFile.new(StringIO.new(content), "application/json", original_filename: "credentials.json")
    end

    def credentials_json(**overrides)
      { service: "open-banking.io", apiBaseUrl: "https://open-banking.io", apiKey: "test-api-key", encryptionKey: { privateKey: PRIVATE_KEY_BASE64 } }.merge(overrides).to_json
    end
end
