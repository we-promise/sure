require "test_helper"

class ApiKeyTest < ActiveSupport::TestCase
  def setup
    @user = users(:family_admin)
    # Clean up any existing API keys for this user to ensure tests start fresh
    @user.api_keys.destroy_all
    @api_key = ApiKey.new(
      user: @user,
      name: "Test API Key",
      key: "test_plain_key_123",
      scopes: [ "read_write" ]
    )
  end

  test "should be valid with valid attributes" do
    assert @api_key.valid?
  end

  test "should require display_key presence after save" do
    @api_key.key = nil
    assert_not @api_key.valid?
  end

  test "should require name presence" do
    @api_key.name = nil
    assert_not @api_key.valid?
    assert_includes @api_key.errors[:name], "can't be blank"
  end

  test "should require scopes presence" do
    @api_key.scopes = nil
    assert_not @api_key.valid?
    assert_includes @api_key.errors[:scopes], "can't be blank"
  end

  test "should require user association" do
    @api_key.user = nil
    assert_not @api_key.valid?
    assert_includes @api_key.errors[:user], "must exist"
  end

  test "should set display_key from key before saving" do
    original_key = @api_key.key
    @api_key.save!

    # display_key should be encrypted but plain_key should return the original
    assert_equal original_key, @api_key.plain_key
  end

  test "should find api key by plain value" do
    plain_key = @api_key.key
    @api_key.save!

    found_key = ApiKey.find_by_value(plain_key)
    assert_equal @api_key, found_key
  end

  test "should return nil when finding by invalid value" do
    @api_key.save!

    found_key = ApiKey.find_by_value("invalid_key")
    assert_nil found_key
  end

  test "should return nil when finding by nil value" do
    @api_key.save!

    found_key = ApiKey.find_by_value(nil)
    assert_nil found_key
  end

  test "key_matches? should work with plain key" do
    plain_key = @api_key.key
    @api_key.save!

    assert @api_key.key_matches?(plain_key)
    assert_not @api_key.key_matches?("wrong_key")
  end

  test "should be active when not revoked and not expired" do
    @api_key.save!

    assert @api_key.active?
  end

  test "should not be active when revoked" do
    @api_key.save!
    @api_key.revoke!

    assert_not @api_key.active?
    assert @api_key.revoked?
  end

  test "should not be active when expired" do
    @api_key.expires_at = 1.day.from_now
    @api_key.save!

    travel_to @api_key.expires_at + 1.second do
      assert_not @api_key.active?
      assert @api_key.expired?
      assert_not_includes ApiKey.active, @api_key
      assert_nil ApiKey.find_by_value(@api_key.plain_key)
    end
  end

  test "should be active when expires_at is in the future" do
    @api_key.expires_at = 1.day.from_now
    @api_key.save!

    assert @api_key.active?
    assert_not @api_key.expired?
  end

  test "should be active when expires_at is nil" do
    @api_key.expires_at = nil
    @api_key.save!

    assert @api_key.active?
    assert_not @api_key.expired?
  end

  test "should generate secure key" do
    key = ApiKey.generate_secure_key

    assert_kind_of String, key
    assert_equal 64, key.length  # hex(32) = 64 characters
    assert key.match?(/\A[0-9a-f]+\z/)  # only hex characters
  end

  test "should update last_used_at when update_last_used! is called" do
    @api_key.save!
    original_time = @api_key.last_used_at

    sleep(0.01)  # Ensure time difference
    @api_key.update_last_used!

    assert_not_equal original_time, @api_key.last_used_at
    assert @api_key.last_used_at > (original_time || Time.at(0))
  end

  test "allows multiple active api keys for the same user" do
    @api_key.save!

    second_key = ApiKey.new(
      user: @user,
      name: "Second API Key",
      key: "another_key_123",
      scopes: [ "read" ]
    )

    assert second_key.valid?
    assert second_key.save
    assert second_key.active?
    assert_equal 2, @user.api_keys.active.count
  end

  test "rejects duplicate name among active keys for the same user" do
    ApiKey.create!(
      user: @user,
      name: "Dup",
      key: "dup_key_123",
      scopes: [ "read" ]
    )

    duplicate = ApiKey.new(
      user: @user,
      name: "Dup",
      key: "dup_key_456",
      scopes: [ "read" ]
    )

    assert_not duplicate.valid?
    assert_includes duplicate.errors.attribute_names, :name
  end

  test "allows reusing the name of a revoked key" do
    first = ApiKey.create!(
      user: @user,
      name: "Reuse",
      key: "reuse_key_123",
      scopes: [ "read" ]
    )
    first.revoke!

    reused = ApiKey.new(
      user: @user,
      name: "Reuse",
      key: "reuse_key_456",
      scopes: [ "read" ]
    )

    assert reused.valid?
  end

  test "allows the same name across different users" do
    ApiKey.create!(
      user: @user,
      name: "Shared",
      key: "shared_key_123",
      scopes: [ "read" ]
    )

    other_user = users(:family_member)
    other_user.api_keys.destroy_all

    other_key = ApiKey.new(
      user: other_user,
      name: "Shared",
      key: "shared_key_456",
      scopes: [ "read" ]
    )

    assert other_key.valid?
  end

  test "should allow active monitoring key alongside active web key" do
    @api_key.save!

    monitoring_key = ApiKey.new(
      user: @user,
      name: "Monitoring API Key",
      key: "monitoring_key_123",
      scopes: [ "read" ],
      source: "monitoring"
    )

    assert monitoring_key.valid?
  end

  test "visible scope excludes the demo monitoring key" do
    # The demo key's exclusion from `.visible` is the revocation guard used by
    # Settings::ApiKeysController#destroy. Lock the invariant so broadening the
    # scope can't silently make the demo key revocable.
    demo_key = ApiKey.create!(
      user: @user,
      name: "Demo Monitoring Key",
      display_key: ApiKey::DEMO_MONITORING_KEY,
      scopes: [ "read" ]
    )

    refute_includes ApiKey.visible, demo_key
    refute_includes @user.api_keys.active.visible, demo_key
  end

  test "should include active api keys in active scope" do
    @api_key.save!
    active_keys = ApiKey.active

    assert_includes active_keys, @api_key
  end

  test "should exclude revoked api keys from active scope" do
    @api_key.save!
    @api_key.revoke!
    active_keys = ApiKey.active

    assert_not_includes active_keys, @api_key
  end

  test "should exclude expired api keys from active scope" do
    @api_key.save!
    @api_key.update!(expires_at: 1.day.ago)
    active_keys = ApiKey.active

    assert_not_includes active_keys, @api_key
  end

  test "should return plain_key for display" do
    original_key = @api_key.key
    @api_key.save!

    assert_equal original_key, @api_key.plain_key
  end

  test "should not allow multiple scopes" do
    @api_key.scopes = [ "read", "read_write" ]
    assert_not @api_key.valid?
    assert_includes @api_key.errors[:scopes], "must be Read Only, Read/Write or one valid permission per area"
  end

  test "should validate scope values" do
    @api_key.scopes = [ "invalid_scope" ]
    assert_not @api_key.valid?
    assert_includes @api_key.errors[:scopes], "must be Read Only, Read/Write or one valid permission per area"
  end

  test "accepts one scope per area" do
    @api_key.scopes = [ "transactions:write", "accounts:read" ]
    assert @api_key.valid?
  end

  test "cannot be created already expired" do
    @api_key.expires_at = 1.minute.ago
    assert_not @api_key.valid?
    assert_includes @api_key.errors[:expires_at], "must be in the future"
  end

  test "an expiration period lasts through the end of its last day in the current time zone" do
    Time.use_zone("America/Montevideo") do
      travel_to Time.zone.local(2026, 1, 10, 22, 30) do
        @api_key.expiration = "30_days"
        @api_key.save!
        assert_equal Time.zone.local(2026, 2, 9).end_of_day.to_i, @api_key.expires_at.to_i
      end
    end
  end

  test "saving a key again keeps its expiration" do
    @api_key.expiration = "30_days"
    @api_key.save!

    travel 1.day do
      assert_no_changes -> { ApiKey.find(@api_key.id).expires_at } do
        @api_key.update!(name: "Renamed")
      end
    end
  end

  test "a custom expiration needs a valid date that has not passed" do
    {
      "" => "can't be blank",
      "not-a-date" => "is invalid",
      "2090-02-30" => "is invalid",
      "+999999-01-01" => "is invalid",
      1.day.ago.to_date.iso8601 => "must be in the future"
    }.each do |date, message|
      @api_key.assign_attributes(expiration: "custom", expires_on: date)
      assert_not @api_key.valid?, date
      assert_includes @api_key.errors[:expires_on], message
    end

    @api_key.expires_on = Date.current.iso8601
    assert @api_key.valid?
    assert_equal Date.current.end_of_day.to_i, @api_key.expires_at.to_i
  end

  test "rejects an unknown expiration instead of never expiring" do
    @api_key.expiration = "forever"
    assert_not @api_key.valid?
    assert @api_key.errors.of_kind?(:expiration, :inclusion)
  end

  test "should prevent destroying demo monitoring api key" do
    demo_key = ApiKey.create!(
      user: @user,
      name: "Demo Monitoring Key",
      display_key: ApiKey::DEMO_MONITORING_KEY,
      scopes: [ "read" ]
    )

    assert_raises(ActiveRecord::RecordNotDestroyed) { demo_key.destroy! }
    assert ApiKey.exists?(demo_key.id)
  end

  test "should prevent revoking demo monitoring api key" do
    demo_key = ApiKey.create!(
      user: @user,
      name: "Demo Monitoring Key",
      display_key: ApiKey::DEMO_MONITORING_KEY,
      scopes: [ "read" ]
    )

    assert_raises(ActiveRecord::RecordNotDestroyed) { demo_key.revoke! }
    demo_key.reload
    assert_nil demo_key.revoked_at
  end

  test "should prevent deleting demo monitoring api key" do
    demo_key = ApiKey.create!(
      user: @user,
      name: "Demo Monitoring Key",
      display_key: ApiKey::DEMO_MONITORING_KEY,
      scopes: [ "read" ]
    )

    assert_raises(ActiveRecord::RecordNotDestroyed) { demo_key.delete }
    assert ApiKey.exists?(demo_key.id)
  end

  test "should allow destroying non-demo api key" do
    api_key = ApiKey.create!(
      user: @user,
      name: "Disposable API Key",
      display_key: "disposable_key_123",
      scopes: [ "read" ]
    )

    assert_difference("ApiKey.count", -1) do
      api_key.destroy!
    end
  end
end
