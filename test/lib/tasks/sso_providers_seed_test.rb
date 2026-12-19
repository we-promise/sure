# frozen_string_literal: true

require "test_helper"
require "rake"

RakeTaskTestHelper.load_task("sso_providers:seed", "sso_providers")

class SsoProvidersSeedTaskTest < ActiveSupport::TestCase
  setup do
    RakeTaskTestHelper.prepare("sso_providers:seed")
    @task = Rake::Task["sso_providers:seed"]
  end

  test "refuses to move a provider that pins its ID token verification" do
    output = with_env_overrides(oidc_env("OIDC_ID_TOKEN_SIGNING_ALG" => "ML-DSA-65")) do
      capture_io { @task.invoke }.first
    end

    assert_includes output, "openid_connect sets id_token_signing_alg"
    assert_includes output, "Seeding completed with errors"
    assert_not SsoProvider.exists?(name: "openid_connect")
  end

  test "moves a provider without a pinned verification policy" do
    with_env_overrides(oidc_env) { capture_io { @task.invoke } }

    assert SsoProvider.exists?(name: "openid_connect", issuer: "https://idp.example.com")
  end

  private
    def oidc_env(overrides = {})
      {
        "OIDC_ISSUER" => "https://idp.example.com",
        "OIDC_CLIENT_ID" => "client-id",
        "OIDC_CLIENT_SECRET" => "client-secret",
        "OIDC_REDIRECT_URI" => "https://sure.example.com/auth/openid_connect/callback",
        "OIDC_ID_TOKEN_SIGNING_ALG" => nil,
        "OIDC_JWKS_URI" => nil
      }.merge(overrides)
    end
end
