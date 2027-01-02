require "test_helper"
require_relative "../../support/plaid_credentials_test_helper"

class Settings::PlaidCredentialsControllerTest < ActionDispatch::IntegrationTest
  include PlaidCredentialsTestHelper

  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    sign_in @admin
  end

  test "the list never shows a secret, and only the end of the client id" do
    plaid_credential = create_plaid_credential(name: "Second Team")

    get settings_plaid_credentials_url

    assert_response :success
    assert_select "td", text: "Second Team"
    assert_includes response.body, I18n.t("settings.plaid_credentials.index.client_id_ending", last4: plaid_credential.client_id.last(4))
    assert_not_includes response.body, plaid_credential.client_id
    assert_not_includes response.body, plaid_credential.secret
  end

  test "an admin sees every set in the family" do
    create_plaid_credential(name: "Admin Team", owner: @admin)
    create_plaid_credential(name: "Member Team", owner: @member)

    get settings_plaid_credentials_url

    assert_select "td", text: "Admin Team"
    assert_select "td", text: "Member Team"
  end

  test "the list names each set's owner" do
    create_plaid_credential(name: "Member Team", owner: @member)

    get settings_plaid_credentials_url

    assert_select "td", text: @member.display_name
  end

  test "the list and the new form explain what the keys are for" do
    get settings_plaid_credentials_url
    assert_select "p", text: I18n.t("settings.plaid_credentials.index.subtitle")

    create_plaid_credential(name: "Second Team")
    get settings_plaid_credentials_url
    assert_select "p", text: I18n.t("settings.plaid_credentials.index.subtitle")

    get new_settings_plaid_credential_url
    assert_select "p", text: I18n.t("settings.plaid_credentials.new.subtitle")
  end

  test "a member may not see the Plaid keys page" do
    sign_in @member

    get settings_plaid_credentials_url

    assert_redirected_to accounts_path
    assert_equal I18n.t("shared.require_admin"), flash[:alert]
  end

  # Bank sync's Plaid panels hold the instance's keys, so only an instance
  # manager sees them; they point to this page for the family's own sets.
  test "Bank sync's Plaid panels link to the Plaid keys page" do
    @admin.update!(role: :super_admin)

    %w[plaid plaid_eu].each do |provider_key|
      get connect_form_settings_providers_path(provider_key: provider_key), headers: { "Turbo-Frame" => "drawer" }

      assert_response :success
      assert_select "turbo-frame#config-connect-form a[href=?]", settings_plaid_credentials_path,
        text: I18n.t("settings.providers.plaid_panel.family_keys_link")
    end
  end

  test "the edit form never shows the secret" do
    plaid_credential = create_plaid_credential

    get edit_settings_plaid_credential_url(plaid_credential)

    assert_response :success
    assert_not_includes response.body, plaid_credential.secret
    assert_select "input[name=?][type=password]:not([value])", "plaid_credential[secret]"
  end

  test "the form warns that the secret would be stored unencrypted" do
    # Load the model before ready? is stubbed. A model first loaded while it
    # returns false has no encrypted attributes for the rest of the process,
    # and later tests fail in a local run (CI eager-loads every model).
    PlaidCredential.new
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(false)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(true)

    get new_settings_plaid_credential_url

    assert_response :success
    assert_includes response.body, I18n.t("settings.providers.provider_setup_encryption_warning.title")
    # The missing-encryption warning comes first; the page doesn't show both.
    assert_not_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
  end

  # Keys derived from a publicly known SECRET_KEY_BASE count as configured, but
  # anyone can compute them, so the secret isn't protected either.
  test "the form warns when encryption keys come from a publicly known secret" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(true)
    ActiveRecordEncryptionConfig.stubs(:explicitly_configured?).returns(false)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(true)
    plaid_credential = create_plaid_credential

    get edit_settings_plaid_credential_url(plaid_credential)

    assert_response :success
    assert_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
    assert_not_includes response.body, I18n.t("settings.providers.provider_setup_encryption_warning.title")
  end

  test "the form has no encryption warning when the keys are set explicitly" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(true)
    ActiveRecordEncryptionConfig.stubs(:explicitly_configured?).returns(true)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(true)

    get new_settings_plaid_credential_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
    assert_not_includes response.body, I18n.t("settings.providers.provider_setup_encryption_warning.title")
  end

  test "an admin may add a set for a member" do
    assert_difference "PlaidCredential.count", 1 do
      post settings_plaid_credentials_url, params: { plaid_credential: credential_params(owner_id: @member.id) }
    end

    assert_redirected_to settings_plaid_credentials_path
    plaid_credential = PlaidCredential.order(:created_at).last
    assert_equal @member, plaid_credential.owner
    assert_equal families(:dylan_family), plaid_credential.family
    assert_equal "secret-new", plaid_credential.secret
  end

  test "a new set without an owner belongs to the admin who adds it" do
    post settings_plaid_credentials_url, params: { plaid_credential: credential_params }

    assert_equal @admin, PlaidCredential.order(:created_at).last.owner
  end

  test "an admin may hand a set to another owner" do
    plaid_credential = create_plaid_credential(owner: @admin)

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { owner_id: @member.id } }

    assert_equal @member, plaid_credential.reload.owner
  end

  test "a set's owner must be in the family" do
    plaid_credential = create_plaid_credential(owner: @admin)

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { owner_id: users(:empty).id } }

    assert_response :unprocessable_entity
    assert_equal @admin, plaid_credential.reload.owner
  end

  # The chosen owner may be deleted while the form is open.
  test "a set's owner must exist" do
    plaid_credential = create_plaid_credential(owner: @admin)

    assert_no_difference -> { PlaidCredential.count } do
      post settings_plaid_credentials_url, params: { plaid_credential: credential_params(owner_id: SecureRandom.uuid) }
    end
    assert_response :unprocessable_entity

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { owner_id: SecureRandom.uuid } }

    assert_response :unprocessable_entity
    assert_equal @admin, plaid_credential.reload.owner
  end

  # Family#create_plaid_item! saves an item with a set under the set's row
  # lock, so an edit or a delete waits for it and then sees the item. The lock
  # is taken through the family, so a set moved to another family since the
  # request looked it up is not changed.
  test "edits and deletes take the set's row lock through the family" do
    plaid_credential = create_plaid_credential
    family_lock = /FROM "plaid_credentials" WHERE "plaid_credentials"."family_id" = .* AND "plaid_credentials"."id" = .* FOR UPDATE/

    assert_queries_match(family_lock) do
      patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { name: "Renamed Team" } }
    end
    assert_equal "Renamed Team", plaid_credential.reload.name

    assert_queries_match(family_lock) do
      delete settings_plaid_credential_url(plaid_credential)
    end
    assert_not PlaidCredential.exists?(plaid_credential.id)
  end

  # User#transfer_to_family! locks the user, then the user's sets. A save
  # takes the chosen owner's row first too, before the owner check.
  test "create and update lock the chosen owner before the set" do
    owner_lock = /FROM "users" WHERE "users"."id" = .* FOR KEY SHARE/

    queries = capture_sql_queries do
      post settings_plaid_credentials_url, params: { plaid_credential: credential_params(owner_id: @member.id) }
    end
    assert_operator queries.index { |sql| sql.match?(owner_lock) }, :<, queries.index { |sql| sql.start_with?('INSERT INTO "plaid_credentials"') }

    plaid_credential = create_plaid_credential(owner: @admin)
    queries = capture_sql_queries do
      patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { owner_id: @member.id } }
    end
    assert_operator queries.index { |sql| sql.match?(owner_lock) }, :<, queries.index { |sql| sql.match?(/FROM "plaid_credentials" WHERE .* FOR UPDATE/) }
    assert_equal @member, plaid_credential.reload.owner
  end

  # A transfer that moved the owner to another family while the save waited
  # for their row, so the owner check runs after it.
  test "a new set is refused for an owner moved away while it was saved" do
    assert_no_difference -> { PlaidCredential.count } do
      moving_to_another_family_at_lock(@member) do
        post settings_plaid_credentials_url, params: { plaid_credential: credential_params(owner_id: @member.id) }
      end
    end

    assert_response :unprocessable_entity
  end

  test "a set is not handed to an owner moved away while it was saved" do
    plaid_credential = create_plaid_credential(owner: @admin)

    moving_to_another_family_at_lock(@member) do
      patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { owner_id: @member.id } }
    end

    assert_response :unprocessable_entity
    assert_equal @admin, plaid_credential.reload.owner
  end

  # The other order: the save holds the owner's row, so a transfer waits for
  # it and then finds the set among the owner's.
  test "a set saved or handed to an owner moves with them afterwards" do
    post settings_plaid_credentials_url, params: { plaid_credential: credential_params(owner_id: @member.id) }
    created = PlaidCredential.order(:created_at).last
    handed = create_plaid_credential(owner: @admin)
    patch settings_plaid_credential_url(handed), params: { plaid_credential: { owner_id: @member.id } }
    new_family = Family.create!(name: "Owner's New Family")

    @member.transfer_to_family!(new_family, role: "member")

    assert_equal new_family, created.reload.family
    assert_equal new_family, handed.reload.family
  end

  # A set loses its owner when that user is deleted.
  test "saving a set that has no owner keeps it without one" do
    plaid_credential = create_plaid_credential
    plaid_credential.update_column(:owner_id, nil)

    get edit_settings_plaid_credential_url(plaid_credential)

    assert_select "select[name=?]", "plaid_credential[owner_id]" do
      assert_select "option[value='']", text: I18n.t("settings.plaid_credentials.form.no_owner")
      assert_select "option[selected]", count: 0
    end

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { owner_id: "", secret: "secret-rotated" } }

    assert_redirected_to settings_plaid_credentials_path
    assert_nil plaid_credential.reload.owner
    assert_equal "secret-rotated", plaid_credential.secret
  end

  # Guests aren't offered as owners, but a set keeps an owner who was made a
  # guest later. Without their option the form would send "No owner".
  test "renaming a set keeps an owner who has since been made a guest" do
    plaid_credential = create_plaid_credential(owner: @member)
    @member.update!(role: "guest")

    get new_settings_plaid_credential_url
    assert_select "option[value=?]", @member.id, count: 0

    get edit_settings_plaid_credential_url(plaid_credential)
    assert_select "select[name=?]", "plaid_credential[owner_id]" do
      assert_select "option[selected][value=?]", @member.id
    end

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { name: "Renamed Team", owner_id: @member.id } }

    assert_redirected_to settings_plaid_credentials_path
    assert_equal "Renamed Team", plaid_credential.reload.name
    assert_equal @member, plaid_credential.owner
  end

  test "a member may not add a set" do
    sign_in @member

    assert_no_difference "PlaidCredential.count" do
      post settings_plaid_credentials_url, params: { plaid_credential: credential_params }
    end

    assert_redirected_to accounts_path
  end

  test "create renders the form again when the set is invalid" do
    assert_no_difference "PlaidCredential.count" do
      post settings_plaid_credentials_url, params: { plaid_credential: credential_params(client_id: "") }
    end

    assert_response :unprocessable_entity
  end

  test "a form shown again after an error never echoes a secret" do
    post settings_plaid_credentials_url, params: { plaid_credential: credential_params(client_id: "", secret: "secret-typed-new") }

    assert_response :unprocessable_entity
    assert_not_includes response.body, "secret-typed-new"

    plaid_credential = create_plaid_credential
    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { name: "", secret: "secret-typed-edit" } }

    assert_response :unprocessable_entity
    assert_not_includes response.body, "secret-typed-edit"
    assert_not_includes response.body, plaid_credential.secret
  end

  # The form offers Europe only to a family in the EU; a crafted request is refused too.
  test "a family outside the EU can't add EU keys" do
    assert_no_difference "PlaidCredential.count" do
      post settings_plaid_credentials_url, params: { plaid_credential: credential_params(plaid_region: "eu") }
    end

    assert_response :unprocessable_entity
  end

  test "a blank secret keeps the current one" do
    plaid_credential = create_plaid_credential
    secret = plaid_credential.secret

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { name: "Renamed", secret: "" } }

    assert_redirected_to settings_plaid_credentials_path
    assert_equal "Renamed", plaid_credential.reload.name
    assert_equal secret, plaid_credential.secret
  end

  test "a new secret replaces the current one" do
    plaid_credential = create_plaid_credential

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { secret: "secret-rotated" } }

    assert_equal "secret-rotated", plaid_credential.reload.secret
  end

  test "the client id can't change while connections use the set" do
    plaid_credential = create_plaid_credential
    link_item(plaid_credential)

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { client_id: "client-other" } }

    assert_response :unprocessable_entity
    assert_not_equal "client-other", plaid_credential.reload.client_id
  end

  test "the edit form locks the client id, environment and region only while connections use the set" do
    plaid_credential = create_plaid_credential

    get edit_settings_plaid_credential_url(plaid_credential)
    assert_select "input[name=?]:not([disabled])", "plaid_credential[client_id]"

    link_item(plaid_credential)

    get edit_settings_plaid_credential_url(plaid_credential)
    assert_select "input[name=?][disabled]", "plaid_credential[client_id]"
    assert_select "select[name=?][disabled]", "plaid_credential[environment]"
    assert_select "select[name=?][disabled]", "plaid_credential[plaid_region]"
    assert_select "input[name=?]:not([disabled])", "plaid_credential[secret]"
  end

  # Members can't manage sets yet, even the ones an admin says are theirs.
  test "a member may not change or remove a set, even one they own" do
    plaid_credential = create_plaid_credential(owner: @member)
    sign_in @member

    get edit_settings_plaid_credential_url(plaid_credential)
    assert_redirected_to accounts_path

    patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { name: "Taken" } }
    assert_redirected_to accounts_path

    assert_no_difference "PlaidCredential.count" do
      delete settings_plaid_credential_url(plaid_credential)
    end
    assert_redirected_to accounts_path
    assert_not_equal "Taken", plaid_credential.reload.name
  end

  test "an admin may not reach another family's set" do
    plaid_credential = create_plaid_credential(family: families(:empty), owner: users(:empty))

    get edit_settings_plaid_credential_url(plaid_credential)

    assert_response :not_found
  end

  test "an admin may not change or remove another family's set" do
    plaid_credential = create_plaid_credential(family: families(:empty), owner: users(:empty))

    assert_no_changes -> { PlaidCredential.find(plaid_credential.id).attributes } do
      patch settings_plaid_credential_url(plaid_credential), params: { plaid_credential: { name: "Taken", secret: "secret-taken" } }
      assert_response :not_found

      delete settings_plaid_credential_url(plaid_credential)
      assert_response :not_found
    end
  end

  test "an unused set can be removed" do
    plaid_credential = create_plaid_credential

    assert_difference "PlaidCredential.count", -1 do
      delete settings_plaid_credential_url(plaid_credential)
    end

    assert_redirected_to settings_plaid_credentials_path
  end

  test "a set that connections use is kept" do
    plaid_credential = create_plaid_credential
    link_item(plaid_credential)

    assert_no_difference "PlaidCredential.count" do
      delete settings_plaid_credential_url(plaid_credential)
    end

    assert_redirected_to settings_plaid_credentials_path
    assert_equal I18n.t("settings.plaid_credentials.destroy.in_use"), flash[:alert]
  end

  private
    def credential_params(**overrides)
      { name: "New Team", plaid_region: "us", environment: "sandbox", client_id: "client-new", secret: "secret-new" }.merge(overrides)
    end

    def link_item(plaid_credential)
      families(:dylan_family).plaid_items.create!(
        name: "Linked Bank",
        plaid_id: "item_#{SecureRandom.hex(6)}",
        access_token: "access-#{SecureRandom.hex(6)}",
        plaid_credential: plaid_credential
      )
    end

    # Moves the user to another family right after the request locks their
    # row, as a transfer that held the row first would have by then.
    def moving_to_another_family_at_lock(user, &block)
      moved = false
      callback = lambda do |*, payload|
        next if moved || !payload[:sql].match?(/FROM "users" WHERE "users"."id" = .* FOR KEY SHARE/)

        moved = true
        User.where(id: user.id).update_all(family_id: families(:empty).id)
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    end
end
