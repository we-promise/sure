require "test_helper"

class Settings::ApiKeysControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.api_keys.destroy_all # Ensure clean state
    sign_in @user
  end

  test "index shows api keys list" do
    ApiKey.create!(
      user: @user,
      name: "Listed Key",
      display_key: "listed_key_123",
      scopes: [ "read" ]
    )

    get settings_api_keys_path
    assert_response :success
    assert_includes response.body, "Listed Key"
  end

  test "new always renders form (no redirect when key exists)" do
    ApiKey.create!(
      user: @user,
      name: "Existing API Key",
      display_key: "existing_key_123",
      scopes: [ "read" ]
    )

    get new_settings_api_key_path
    assert_response :success
  end

  test "new shows the name hint under the field and points the input at it" do
    get new_settings_api_key_path
    assert_response :success

    assert_select "p#api_key_name_help_text", text: "Choose a descriptive name to help you identify this key later."
    assert_select "input[name='api_key[name]'][aria-describedby=?]", "api_key_name_help_text"
    assert_select "input[help_text]", count: 0
  end

  test "create makes a new key without revoking existing keys" do
    existing = ApiKey.create!(
      user: @user,
      name: "Existing API Key",
      display_key: "existing_key_123",
      scopes: [ "read" ]
    )

    assert_difference "ApiKey.count", 1 do
      post settings_api_keys_path, params: {
        api_key: {
          name: "Brand New Key",
          scopes: "read_write"
        }
      }
    end

    new_key = @user.api_keys.active.visible.find_by(name: "Brand New Key")
    assert new_key.present?
    assert_redirected_to settings_api_key_path(new_key, newly_created: true)

    existing.reload
    refute existing.revoked?
    assert_includes new_key.scopes, "read_write"

    log = SecurityAuditLog.where(user: @user, event_type: "api_key_created").last
    assert_equal new_key.id, log.metadata["api_key_id"]
  end

  test "create does not persist the key when the audit log write fails" do
    SecurityAuditLog.stubs(:log_api_key_created!).raises(ActiveRecord::RecordInvalid.new(SecurityAuditLog.new))

    assert_no_difference "ApiKey.count" do
      post settings_api_keys_path, params: {
        api_key: {
          name: "Never Persisted Key",
          scopes: "read"
        }
      }
    end

    assert_response :unprocessable_entity
    assert_nil @user.api_keys.find_by(name: "Never Persisted Key")
    # Distinct from a validation failure (blank name, etc.): the key itself
    # was valid, so the form re-render must say so rather than showing a
    # blank/misleading error with nothing on the form explaining it.
    assert_equal I18n.t("settings.api_keys.create.creation_failed"), flash[:alert]
  end

  test "create rejects blank name" do
    assert_no_difference "ApiKey.count" do
      post settings_api_keys_path, params: {
        api_key: {
          name: "",
          scopes: "read"
        }
      }
    end

    assert_response :unprocessable_entity
  end

  test "create rejects blank scopes" do
    assert_no_difference "ApiKey.count" do
      post settings_api_keys_path, params: {
        api_key: {
          name: "No Scopes Key",
          scopes: []
        }
      }
    end

    assert_response :unprocessable_entity
  end

  test "create stores only the areas granted to a custom key" do
    create_key(scopes: "custom", permissions: { transactions: "write", accounts: "read", budgets: "none", exports: "" })

    assert_equal %w[accounts:read transactions:write], created_key.scopes.sort

    get settings_api_key_path(created_key)
    assert_includes response.body, "Transactions: Read/Write"
  end

  test "create ignores area permissions unless custom access is chosen" do
    create_key(scopes: "read", permissions: { transactions: "write" })
    assert_equal %w[read], created_key.scopes
  end

  test "create rejects custom access that grants nothing, or a level the area does not have" do
    [ {}, { transactions: "none" }, { transactions: "admin" }, { budgets: "write" }, { unknown: "read" } ].each do |permissions|
      assert_no_difference "ApiKey.count", permissions.inspect do
        create_key(scopes: "custom", permissions: permissions)
      end
      assert_response :unprocessable_entity
    end
  end

  test "a rejected form keeps the chosen permissions and expiration" do
    create_key(name: "", scopes: "custom", permissions: { transactions: "write" }, expiration: "custom", expires_on: "2090-05-04")

    assert_response :unprocessable_entity
    assert_select "input[type=radio][value=custom][checked]"
    assert_select "select[name='api_key[permissions][transactions]'] option[selected][value=write]"
    assert_select "select[name='api_key[expiration]'] option[selected][value=custom]"
    assert_select "input[name='api_key[expires_on]'][value='2090-05-04']"
  end

  test "new keys expire after 90 days unless another choice is made" do
    get new_settings_api_key_path
    assert_select "select[name='api_key[expiration]'] option[selected][value='90_days']"

    create_key(scopes: "read")
    assert_in_delta 90.days.from_now, created_key.expires_at, 1.day
    log = SecurityAuditLog.where(user: @user, event_type: "api_key_created").last
    assert_equal created_key.expires_at.to_i, Time.zone.parse(log.metadata["expires_at"]).to_i
  end

  test "create honors each expiration choice" do
    create_key(name: "Year", scopes: "read", expiration: "1_year")
    assert_in_delta 1.year.from_now, created_key("Year").expires_at, 1.day

    create_key(name: "Never", scopes: "read", expiration: "none")
    assert_nil created_key("Never").expires_at
  end

  test "create rejects an expiration that is missing its date, past or unknown" do
    [ { expiration: "custom" }, { expiration: "custom", expires_on: 1.week.ago.to_date }, { expiration: "" }, { expiration: "never" } ].each do |choice|
      assert_no_difference "ApiKey.count", choice.inspect do
        create_key(scopes: "read", **choice)
      end
      assert_response :unprocessable_entity
    end
  end

  test "create rejects duplicate active name" do
    ApiKey.create!(
      user: @user,
      name: "Dup",
      display_key: "dup_key_123",
      scopes: [ "read" ]
    )

    assert_no_difference "ApiKey.count" do
      post settings_api_keys_path, params: {
        api_key: {
          name: "Dup",
          scopes: "read_write"
        }
      }
    end

    assert_response :unprocessable_entity
  end

  test "show renders a key" do
    created_key = ApiKey.create!(
      user: @user,
      name: "Test API Key",
      display_key: "test_key_123",
      scopes: [ "read" ]
    )

    get settings_api_key_path(created_key)
    assert_response :success
    assert_includes response.body, "Test API Key"
  end

  test "show renders the newly created confirmation" do
    created_key = ApiKey.create!(
      user: @user,
      name: "Fresh Key",
      display_key: "fresh_key_123",
      scopes: [ "read" ]
    )

    get settings_api_key_path(created_key, newly_created: true)
    assert_response :success
    assert_includes response.body, created_key.plain_key
    assert_select "h3", text: I18n.t("settings.api_keys.show.newly_created.heading")
  end

  test "show 404s on another user's key" do
    other_user = users(:family_member)
    other_user.api_keys.destroy_all
    other_key = ApiKey.create!(
      user: other_user,
      name: "Other User Key",
      display_key: "other_user_key_123",
      scopes: [ "read" ]
    )

    get settings_api_key_path(other_key)
    assert_response :not_found
  end

  test "destroy revokes the targeted key only" do
    key1 = ApiKey.create!(
      user: @user,
      name: "Key One",
      display_key: "key_one_123",
      scopes: [ "read" ]
    )
    key2 = ApiKey.create!(
      user: @user,
      name: "Key Two",
      display_key: "key_two_123",
      scopes: [ "read_write" ]
    )

    delete settings_api_key_path(key1)
    assert_redirected_to settings_api_keys_path

    key1.reload
    key2.reload
    assert key1.revoked?
    refute key2.revoked?

    log = SecurityAuditLog.where(user: @user, event_type: "api_key_revoked").last
    assert_equal key1.id, log.metadata["api_key_id"]
  end

  test "destroy still revokes and reports success when the audit log write fails" do
    key = ApiKey.create!(
      user: @user,
      name: "Key One",
      display_key: "key_one_audit_fail_123",
      scopes: [ "read" ]
    )
    SecurityAuditLog.stubs(:log_api_key_revoked!).raises(ActiveRecord::RecordInvalid.new(SecurityAuditLog.new))

    delete settings_api_key_path(key)

    assert_redirected_to settings_api_keys_path
    assert_equal I18n.t("settings.api_keys.destroy.revoked_successfully"), flash[:notice]
    assert key.reload.revoked?
  end

  test "destroy still revokes and reports success when the audit log write raises a database error" do
    key = ApiKey.create!(
      user: @user,
      name: "Key One",
      display_key: "key_one_db_error_123",
      scopes: [ "read" ]
    )
    SecurityAuditLog.stubs(:log_api_key_revoked!).raises(ActiveRecord::StatementInvalid.new("connection lost"))

    delete settings_api_key_path(key)

    assert_redirected_to settings_api_keys_path
    assert_equal I18n.t("settings.api_keys.destroy.revoked_successfully"), flash[:notice]
    assert key.reload.revoked?
  end

  test "destroy of a nonexistent key does not write an audit log" do
    other_user = users(:family_member)
    other_user.api_keys.destroy_all
    other_key = ApiKey.create!(
      user: other_user,
      name: "Other User Key",
      display_key: "other_user_key_#{SecureRandom.hex(8)}",
      scopes: [ "read" ]
    )

    assert_no_difference "SecurityAuditLog.count" do
      delete settings_api_key_path(other_key)
    end
    assert_response :not_found
  end

  test "destroy cannot revoke demo monitoring key" do
    # set_api_key scopes to .visible which EXCLUDES the demo key, so the
    # demo key id is not found by the controller and the request 404s
    # before reaching the cannot_revoke branch.
    demo_key = ApiKey.create!(
      user: @user,
      name: "Demo Monitoring Key",
      display_key: ApiKey::DEMO_MONITORING_KEY,
      scopes: [ "read" ]
    )

    delete settings_api_key_path(demo_key)
    assert_response :not_found

    demo_key.reload
    refute demo_key.revoked?
  end

  test "create generates a secure random API key" do
    post settings_api_keys_path, params: {
      api_key: {
        name: "Random Key Test",
        scopes: "read"
      }
    }

    created_key = @user.api_keys.active.visible.find_by(name: "Random Key Test")
    assert created_key.present?
    assert_redirected_to settings_api_key_path(created_key, newly_created: true)
    assert_includes created_key.scopes, "read"
    assert_equal 64, created_key.plain_key.length
  end

  # API keys are user-scoped self-management: a member manages their own keys
  # (a key carries only the owning user's permissions, and members reach this
  # page via the Reports CSV/export flow). Do NOT add an admin gate here.
  test "non-admin member can view API keys list" do
    sign_in users(:family_member)
    get settings_api_keys_path
    assert_response :success
  end

  test "non-admin member can create their own API key" do
    member = users(:family_member)
    member.api_keys.destroy_all
    sign_in member

    assert_difference "ApiKey.count", 1 do
      post settings_api_keys_path, params: {
        api_key: { name: "Member Key", scopes: "read" }
      }
    end

    new_key = member.api_keys.active.visible.find_by(name: "Member Key")
    assert new_key.present?
    assert_redirected_to settings_api_key_path(new_key, newly_created: true)
  end

  test "custom expiration uses the family's date, not the server's" do
    @user.family.update!(timezone: "America/Montevideo")

    travel_to Time.utc(2026, 6, 10, 1, 0) do
      get new_settings_api_key_path
      assert_select "input[name='api_key[expires_on]'][min='2026-06-09']"

      post settings_api_keys_path, params: {
        api_key: { name: "Last day", scopes: "read", expiration: "custom", expires_on: "2026-06-09" }
      }
      expires_at = @user.api_keys.find_by!(name: "Last day").expires_at
      assert_equal Time.utc(2026, 6, 10, 2, 59, 59), expires_at.change(usec: 0)
    end
  end

  private
    def create_key(name: "Scoped Key", **attributes)
      post settings_api_keys_path, params: { api_key: { name: name, **attributes } }
    end

    def created_key(name = "Scoped Key")
      @user.api_keys.find_by!(name: name)
    end
end
