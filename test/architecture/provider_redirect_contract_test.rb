require "test_helper"

# HTTParty resends login headers wherever a redirect points. Every HTTParty client therefore
# stays on its own origin (SameOriginRedirects), follows no redirects, or is listed here with
# the reason it has no login a redirect could carry off.
class ProviderRedirectContractTest < ActiveSupport::TestCase
  CLIENT = /^\s*include (?:::)?(?:Proxied)?H(?:TTP|ttp)arty\b/
  GUARDED = /^\s*(?:include SameOriginRedirects|no_follow true)\b/

  NO_LOGIN = "sends no login"
  LOGIN_IN_URL = "sends its login in the URL, which HTTParty does not copy to the redirect's"
  ALLOWED = {
    "app/models/concerns/proxied_httparty.rb" => "includes HTTParty for the clients, which are each checked",
    "app/models/provider/blockscout.rb" => NO_LOGIN,
    "app/models/provider/cosmos_rest.rb" => NO_LOGIN,
    "app/models/provider/defi_llama.rb" => NO_LOGIN,
    "app/models/provider/etherscan.rb" => LOGIN_IN_URL,
    "app/models/provider/fio.rb" => LOGIN_IN_URL,
    "app/models/provider/ibkr_flex.rb" => LOGIN_IN_URL,
    "app/models/provider/jupiter_tokens.rb" => NO_LOGIN,
    "app/models/provider/mempool_space.rb" => NO_LOGIN,
    "app/models/provider/polkadot_sidecar.rb" => NO_LOGIN,
    "app/models/provider/simplefin.rb" => "sets follow_redirects: false on each request",
    "app/models/provider/solana_rpc.rb" => NO_LOGIN
  }.freeze

  test "every HTTParty client that sends a login guards its redirects" do
    clients = Dir[Rails.root.join("{app,lib}/**/*.{rb,tt}")].select { File.read(_1).match?(CLIENT) }
    unguarded = clients.reject { File.read(_1).match?(GUARDED) }.map { Pathname(_1).relative_path_from(Rails.root).to_s }

    assert_includes clients, Rails.root.join("lib/generators/provider/family/templates/provider_sdk.rb.tt").to_s
    assert_equal ALLOWED.keys.sort, unguarded.sort,
      "Add `include SameOriginRedirects` after `include ProxiedHttparty`, or list the file with a reason"
  end
end
