require "test_helper"

class BunqItemTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = BunqItem.create!(family: @family, name: "bunq", api_key: "key-one")
    @item.update!(
      installation_id: "176363167",
      installation_token: "installation-token",
      device_server_id: "5355030",
      session_token: "session-token",
      bunq_user_id: "3853364",
      private_key: OpenSSL::PKey::RSA.new(2048).to_pem
    )
  end

  # bunq binds an installation token to the key that created it. Keeping the old context
  # after a key change leaves device-server answering 400 "Incorrect API key or IP
  # address" forever, which is exactly how the deployed connection got stuck.
  test "rotating the api key drops the bunq api context" do
    @item.update!(api_key: "key-two")
    @item.reload

    assert_equal "key-two", @item.api_key
    assert_nil @item.installation_id
    assert_nil @item.installation_token
    assert_nil @item.device_server_id
    assert_nil @item.session_token
    assert_nil @item.bunq_user_id
    assert_nil @item.private_key
  end

  test "a change that leaves the api key alone keeps the context" do
    @item.update!(name: "renamed connection")
    @item.reload

    assert_equal "176363167", @item.installation_id
    assert_equal "3853364", @item.bunq_user_id
  end
end
