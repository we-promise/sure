# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261229183000_start_legacy_mcp_transition")

class StartLegacyMcpTransitionMigrationTest < ActiveSupport::TestCase
  setup do
    @legacy_app = create_application(scopes: "read_write", confidential: false)
  end

  test "starts a single 90 day window without reclassifying ambiguous registrations" do
    registration = @legacy_app.attributes
    assert_not Oauth::LegacyMcpScope.active?
    run_migration
    assert_equal registration, @legacy_app.reload.attributes
    start = Setting.find_by!(var: "mcp_legacy_scope_transition").created_at.utc
    travel_to(start + 90.days - 1.second, with_usec: true) { assert Oauth::LegacyMcpScope.active? }
    travel_to(start + 90.days, with_usec: true) { assert_not Oauth::LegacyMcpScope.active? }
    travel_to(start + 91.days) do
      run_migration
      assert_not Oauth::LegacyMcpScope.active?
    end
  end

  test "leaves the first-party mobile registration unchanged" do
    mobile = Doorkeeper::Application.create!(
      name: MobileDevice::OAUTH_APPLICATION_NAME, redirect_uri: MobileDevice::CALLBACK_URL,
      scopes: "read_write", confidential: false
    )
    original = mobile.attributes
    run_migration
    assert_equal original, mobile.reload.attributes
  end

  test "leaves confidential applications and other scope combinations unchanged" do
    applications = [
      create_application(scopes: "read_write", confidential: true),
      create_application(scopes: "read", confidential: false),
      create_application(scopes: "mcp:read_write", confidential: false),
      create_application(scopes: "read read_write", confidential: false)
    ]
    original_attributes = applications.map(&:attributes)

    run_migration

    assert_equal original_attributes, applications.map { |app| app.reload.attributes }
  end

  test "preserves existing tokens and authorization grants during the transition" do
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: @legacy_app,
      resource_owner_id: users(:family_admin).id,
      scopes: "read_write",
      expires_in: 1.year,
      use_refresh_token: true
    )
    grant = Doorkeeper::AccessGrant.create!(
      application: @legacy_app,
      resource_owner_id: users(:family_admin).id,
      redirect_uri: @legacy_app.redirect_uri,
      scopes: "read_write",
      expires_in: 10.minutes
    )
    token_attributes = token.attributes
    grant_attributes = grant.attributes

    run_migration

    assert_equal token_attributes, token.reload.attributes
    assert_equal grant_attributes, grant.reload.attributes
  end

  test "retries leave the original registration intact" do
    run_migration
    migrated_attributes = @legacy_app.reload.attributes

    run_migration

    assert_equal migrated_attributes, @legacy_app.reload.attributes
  end

  test "refuses to reset the cutoff on rollback" do
    assert_raises ActiveRecord::IrreversibleMigration do
      ActiveRecord::Migration.suppress_messages { StartLegacyMcpTransition.new.down }
    end
  end

  private

    def create_application(scopes:, confidential:)
      Doorkeeper::Application.create!(
        name: "Migration Client #{SecureRandom.hex(4)}",
        redirect_uri: "https://claude.ai/callback",
        scopes: scopes,
        confidential: confidential
      )
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages { StartLegacyMcpTransition.new.up }
    end
end
