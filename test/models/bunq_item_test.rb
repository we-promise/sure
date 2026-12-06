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

  # The setup form offers the endpoint as a Production/Sandbox choice, so the column
  # only ever holds a sandbox URL or nothing. Pure production keeps resolving the
  # client's constant rather than a value stored here.
  test "the stored endpoint maps to the setup form's choice" do
    assert_nil @item.api_base_url
    assert_equal :production, @item.api_base_url_choice
    assert_equal Provider::Bunq::PRODUCTION_BASE_URL, Provider::Bunq.new(@item).base_url

    @item.update!(api_base_url: Provider::Bunq::SANDBOX_BASE_URL)
    assert_equal :sandbox, @item.api_base_url_choice
  end

  # The API key travels in the setup request bodies, so the row may only ever name
  # bunq's own endpoints: a family admin cannot point the server at their own host.
  test "any endpoint but production or sandbox is refused" do
    @item.api_base_url = "https://bunq-proxy.example.com/v1"

    assert_not @item.valid?
    assert_includes @item.errors[:api_base_url], "must be the bunq production or sandbox endpoint"

    @item.api_base_url = Provider::Bunq::PRODUCTION_BASE_URL
    assert_not @item.valid?, "production is stored blank, so the URL itself is not a value"

    @item.api_base_url = nil
    assert @item.valid?
  end

  # bunq reports cancelled and pending-acceptance monetary accounts in the same
  # list as live ones; only an ACTIVE account can become a Sure account.
  # A joint monetary account is shared, so two connections — even of different
  # families — can be given the same bunq account id. Uniqueness belongs to the
  # connection, not to the whole table.
  # bunq reports what a credit card owes as a negative balance; Sure keeps a
  # liability's debt positive, and the setup flow uses this as the opening balance.
  test "a liability's opening balance is the debt, not bunq's negative sign" do
    account = @item.bunq_accounts.create!(
      bunq_account_id: "42", name: "Card", currency: "EUR", current_balance: -100
    )

    assert_equal BigDecimal("-100"), account.balance_for("Depository")
    assert_equal BigDecimal("100"), account.balance_for("CreditCard")
    assert_equal BigDecimal("100"), account.balance_for("Loan")
  end

  test "two connections can store the same bunq account id" do
    family = families(:empty)
    first = BunqItem.create!(family: family, name: "first", api_key: "k1")
    second = BunqItem.create!(family: family, name: "second", api_key: "k2")

    first.bunq_accounts.create!(bunq_account_id: "42", name: "Joint", currency: "EUR")
    second.bunq_accounts.create!(bunq_account_id: "42", name: "Joint", currency: "EUR")

    assert_equal 2, BunqAccount.where(bunq_account_id: "42").count
    assert_raises(ActiveRecord::RecordNotUnique) do
      BunqAccount.transaction(requires_new: true) do
        first.bunq_accounts.create!(bunq_account_id: "42", name: "Duplicate", currency: "EUR")
      end
    end
  end

  # The API key is posted in the installation and device handshakes, so a plaintext
  # endpoint would leak it to the network path.
  test "refuses a plaintext api endpoint" do
    item = BunqItem.new(family: families(:empty), name: "bunq", api_key: "key",
                        api_base_url: "http://public-api.sandbox.bunq.com/v1")

    refute item.valid?
    assert_includes item.errors[:api_base_url], "must be an https URL"
  end

  test "accepts an https or blank api endpoint" do
    assert BunqItem.new(family: families(:empty), name: "bunq", api_key: "key",
                        api_base_url: Provider::Bunq::SANDBOX_BASE_URL).valid?
    assert BunqItem.new(family: families(:empty), name: "bunq", api_key: "key", api_base_url: nil).valid?
  end

  test "unlinked_bunq_accounts offers only active accounts" do
    active = create_account("1", "Active", "EUR", "ACTIVE")
    create_account("2", "Closed", "SEK", "CANCELLED")
    create_account("3", "Invite", "EUR", "PENDING_ACCEPTANCE")
    create_account("4", "Dormant", "EUR", "INACTIVE")

    assert_equal [ active ], @item.unlinked_bunq_accounts.to_a
    assert_equal 1, @item.unlinked_accounts_count
  end

  # A linked account is no longer on offer, whatever its status.
  test "unlinked_bunq_accounts drops the ones already linked" do
    active = create_account("1", "Active", "EUR", "ACTIVE")
    account = @family.accounts.create!(name: "Sure side", currency: "EUR", accountable: Depository.new, balance: 0)
    active.ensure_account_provider!(account)

    assert_empty @item.unlinked_bunq_accounts.to_a
    assert_equal 0, @item.unlinked_accounts_count
  end

  private

    def create_account(bunq_account_id, name, currency, account_status)
      @item.bunq_accounts.create!(
        bunq_account_id: bunq_account_id,
        name: name,
        currency: currency,
        account_status: account_status,
        account_type: "checking",
        provider: "bunq"
      )
    end
end
