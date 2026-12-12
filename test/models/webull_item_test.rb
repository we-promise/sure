# frozen_string_literal: true

require "test_helper"

class WebullItemTest < ActiveSupport::TestCase
  setup do
    @item = families(:empty).webull_items.create!(name: "Webull", app_key: "key", app_secret: "secret")
  end

  test "asks Webull for a token and waits for approval in the app" do
    Provider::Webull.any_instance.expects(:create_token).returns({ token: "tok", expires: 1_900_000_000_000, status: "PENDING" })

    error = assert_raises(Provider::Webull::AuthorizationPendingError) { @item.authorized_webull_provider! }

    assert_match "Webull app", error.message
    @item.reload
    assert_equal "tok", @item.access_token
    assert_equal "PENDING", @item.access_token_status
    assert_not @item.access_token_usable?
  end

  test "uses the token once the request is approved" do
    @item.update!(access_token: "tok", access_token_status: "PENDING")
    Provider::Webull.any_instance.expects(:check_token).with("tok").returns({ token: "tok", expires: 1_900_000_000_000, status: "NORMAL" })
    Provider::Webull.any_instance.expects(:create_token).never

    provider = @item.authorized_webull_provider!

    assert_instance_of Provider::Webull, provider
    assert @item.reload.access_token_usable?
    assert_equal Time.zone.at(1_900_000_000), @item.access_token_expires_at
  end

  test "requests a new token when the old one lapsed" do
    @item.update!(access_token: "old", access_token_status: "PENDING")
    Provider::Webull.any_instance.expects(:check_token).returns({ token: "old", expires: 1, status: "INVALID" })
    Provider::Webull.any_instance.expects(:create_token).returns({ token: "new", expires: 1_900_000_000_000, status: "NORMAL" })

    @item.authorized_webull_provider!

    assert_equal "new", @item.reload.access_token
  end

  test "skips Webull's token check while the token is usable" do
    @item.update!(access_token: "tok", access_token_status: "NORMAL")
    Provider::Webull.any_instance.expects(:check_token).never
    Provider::Webull.any_instance.expects(:create_token).never

    @item.authorized_webull_provider!
  end

  test "does not keep a token issued for keys replaced mid-request" do
    item_id = @item.id
    provider = Object.new
    provider.define_singleton_method(:create_token) do
      WebullItem.find(item_id).update!(app_secret: "rotated")
      { token: "stale", expires: 1_900_000_000_000, status: "NORMAL" }
    end
    @item.stubs(:webull_provider).returns(provider)

    assert_raises(Provider::Webull::AuthorizationPendingError) { @item.authorized_webull_provider! }

    assert_nil @item.reload.access_token
  end

  test "changing the keys clears a token stored after the edit loaded" do
    edit = WebullItem.find(@item.id)
    WebullItem.find(@item.id).update!(access_token: "stale", access_token_status: "NORMAL")

    edit.update!(app_secret: "rotated")

    @item.reload
    assert_nil @item.access_token
    assert_nil @item.access_token_status
  end

  test "normalizes the currency Webull reports" do
    assert_equal "USD", WebullAccount.currency_for({ currency: "usd" })
    assert_equal "USD", WebullAccount.currency_for({ currency: "US$" })
  end

  test "changing the keys forgets the token" do
    @item.update!(access_token: "tok", access_token_status: "NORMAL")

    @item.update!(app_secret: "rotated")

    assert_nil @item.reload.access_token
    assert_nil @item.access_token_status
  end
end
