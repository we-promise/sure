# frozen_string_literal: true

require "test_helper"

class ProviderLoaderTest < ActiveSupport::TestCase
  setup do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Rails.application.stubs(:config_for).with(:auth).returns({ "providers" => [ pinned_provider ] })
    Rails.cache.write(ProviderLoader::CACHE_KEY, [ pinned_provider.except(:id_token_signing_alg) ])
  end

  test "serves the cached configuration by default" do
    assert_nil ProviderLoader.load_providers.first[:id_token_signing_alg]
  end

  test "refresh ignores a configuration cached before a deploy and replaces it" do
    assert_equal "ML-DSA-65", ProviderLoader.load_providers(refresh: true).first[:id_token_signing_alg]
    assert_equal "ML-DSA-65", ProviderLoader.load_providers.first[:id_token_signing_alg]
  end

  private
    def pinned_provider
      { strategy: "openid_connect", name: "openid_connect", id_token_signing_alg: "ML-DSA-65" }
    end
end
