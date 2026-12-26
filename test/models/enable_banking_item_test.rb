require "test_helper"

class EnableBankingItemTest < ActiveSupport::TestCase
  setup do
    @item = EnableBankingItem.new(
      family: families(:dylan_family),
      name: "Test",
      country_code: "DE",
      application_id: "app",
      client_certificate: "cert"
    )
  end

  # The settings panel labels the field as a private key, so the validation
  # message has to use the same name.
  test "a missing private key is reported as a private key" do
    @item.client_certificate = nil

    assert_not @item.valid?(:create)
    assert_includes @item.errors.full_messages, "Private key can't be blank"

    I18n.with_locale(:de) do
      assert_equal "Privater Schlüssel", EnableBankingItem.human_attribute_name(:client_certificate)
    end
  end

  test "select_auth_method prefers REDIRECT over DECOUPLED and EMBEDDED" do
    aspsp = {
      auth_methods: [
        { name: "decoupled_app", approach: "DECOUPLED" },
        { name: "redirect_web", approach: "REDIRECT" },
        { name: "embedded_form", approach: "EMBEDDED" }
      ]
    }.with_indifferent_access

    selected = @item.send(:select_auth_method, aspsp, "personal")

    assert_equal "redirect_web", selected[:name]
    assert_equal "REDIRECT", selected[:approach]
  end

  test "select_auth_method falls back to DECOUPLED when no REDIRECT exists" do
    aspsp = {
      auth_methods: [
        { name: "embedded_form", approach: "EMBEDDED" },
        { name: "decoupled_app", approach: "DECOUPLED" }
      ]
    }.with_indifferent_access

    selected = @item.send(:select_auth_method, aspsp, "personal")

    assert_equal "decoupled_app", selected[:name]
    assert_equal "DECOUPLED", selected[:approach]
  end

  test "select_auth_method filters by psu_type when methods declare one" do
    aspsp = {
      auth_methods: [
        { name: "business_redirect", approach: "REDIRECT", psu_type: "business" },
        { name: "personal_decoupled", approach: "DECOUPLED", psu_type: "personal" }
      ]
    }.with_indifferent_access

    selected = @item.send(:select_auth_method, aspsp, "personal")

    assert_equal "personal_decoupled", selected[:name]
  end

  test "select_auth_method ignores hidden methods" do
    aspsp = {
      auth_methods: [
        { name: "hidden_redirect", approach: "REDIRECT", hidden_method: true },
        { name: "decoupled_app", approach: "DECOUPLED" }
      ]
    }.with_indifferent_access

    selected = @item.send(:select_auth_method, aspsp, "personal")

    assert_equal "decoupled_app", selected[:name]
  end

  test "select_auth_method returns nil when no auth methods present" do
    assert_nil @item.send(:select_auth_method, { auth_methods: [] }.with_indifferent_access, "personal")
  end

  BPER_ASPSP = {
    name: "BPER Banca",
    country: "IT",
    psu_types: [ "personal", "business" ],
    maximum_consent_validity: 15552000,
    auth_methods: [
      { name: "SMART", title: "Servizi digitali Smart", psu_type: "personal", approach: "REDIRECT", hidden_method: false },
      { name: "BPERCARD", title: "Area Riservata Carte", psu_type: "personal", approach: "REDIRECT", hidden_method: false },
      { name: "CORPORATE", title: "Corporate Banking", psu_type: "business", approach: "REDIRECT", hidden_method: false }
    ]
  }.freeze

  test "select_auth_method uses the preferred method when the ASPSP offers it" do
    aspsp = BPER_ASPSP.deep_dup.with_indifferent_access

    selected = @item.send(:select_auth_method, aspsp, "personal", preferred: "BPERCARD")

    assert_equal({ name: "BPERCARD", approach: "REDIRECT" }, selected)
  end

  test "select_auth_method keeps choosing automatically without a preference" do
    aspsp = BPER_ASPSP.deep_dup.with_indifferent_access

    assert_equal "SMART", @item.send(:select_auth_method, aspsp, "personal")[:name]
  end

  test "select_auth_method ignores a preferred method the ASPSP no longer offers" do
    aspsp = BPER_ASPSP.deep_dup.with_indifferent_access

    assert_equal "SMART", @item.send(:select_auth_method, aspsp, "personal", preferred: "GONE")[:name]
  end

  test "auth_method_choices lists the PSU type's methods only when there is a choice" do
    aspsp = BPER_ASPSP.deep_dup.with_indifferent_access

    assert_equal %w[SMART BPERCARD], EnableBankingItem.auth_method_choices(aspsp, "personal").map { |m| m[:name] }
    assert_empty EnableBankingItem.auth_method_choices(aspsp, "business")
  end

  test "auth_method_choices leaves out hidden methods" do
    aspsp = {
      auth_methods: [
        { name: "web", approach: "REDIRECT" },
        { name: "hidden", approach: "REDIRECT", hidden_method: true }
      ]
    }.with_indifferent_access

    assert_empty EnableBankingItem.auth_method_choices(aspsp, "personal")
  end

  test "auth_method_choices offers the methods of the PSU type the authorization will use" do
    aspsp = {
      psu_types: [ "business" ],
      auth_methods: [
        { name: "web", approach: "REDIRECT" },
        { name: "corporate", psu_type: "business", approach: "REDIRECT" }
      ]
    }.with_indifferent_access

    assert_equal %w[web corporate], EnableBankingItem.auth_method_choices(aspsp, "personal").map { |m| m[:name] }
  end

  test "auth_method_choices leaves out methods without a name" do
    aspsp = {
      auth_methods: [
        { name: "web", approach: "REDIRECT" },
        { title: "Card area", approach: "REDIRECT" }
      ]
    }.with_indifferent_access

    assert_empty EnableBankingItem.auth_method_choices(aspsp, "personal")
  end

  test "begin_authorization! sends the picked method and returns it without storing it" do
    @item.save!
    @item.stubs(:fetch_aspsp_data).returns(BPER_ASPSP.deep_dup.with_indifferent_access)
    provider = mock("provider")
    @item.stubs(:enable_banking_provider).returns(provider)
    provider.expects(:start_authorization)
            .with { |**kwargs| kwargs[:auth_method] == "BPERCARD" }
            .returns(url: "https://api.enablebanking.com/auth/x", authorization_id: "auth_1")

    start = @item.begin_authorization!(redirect_url: "https://example.com/cb", state: "s", aspsp_name: "BPER Banca", auth_method: "BPERCARD")

    assert_equal "https://api.enablebanking.com/auth/x", start.url
    assert_equal "BPERCARD", start.auth_method
    assert_nil @item.reload.aspsp_auth_method
  end

  test "begin_authorization! reuses the stored method on reconnect" do
    @item.aspsp_auth_method = "BPERCARD"
    @item.aspsp_name = "BPER Banca"
    @item.save!
    @item.stubs(:fetch_aspsp_data).returns(BPER_ASPSP.deep_dup.with_indifferent_access)
    provider = mock("provider")
    @item.stubs(:enable_banking_provider).returns(provider)
    provider.expects(:start_authorization)
            .with { |**kwargs| kwargs[:auth_method] == "BPERCARD" }
            .returns(url: "https://api.enablebanking.com/auth/x", authorization_id: "auth_1")

    start = @item.begin_authorization!(redirect_url: "https://example.com/cb", state: "s")

    assert_equal "BPERCARD", start.auth_method
  end

  test "a saved method the ASPSP now offers only to another PSU type is not reused" do
    aspsp = BPER_ASPSP.deep_dup.with_indifferent_access
    aspsp[:auth_methods].find { |m| m[:name] == "BPERCARD" }[:psu_type] = "business"

    selected = @item.send(:select_auth_method, aspsp, "personal", preferred: "BPERCARD")

    assert_equal "SMART", selected[:name]
  end

  test "complete_authorization stores the method of the login that completed" do
    @item.aspsp_auth_method = "BPERCARD"
    @item.save!
    @item.stubs(:enable_banking_provider).returns(stub(create_session: { session_id: "sess", accounts: [] }))

    @item.complete_authorization(code: "code", auth_method: "SMART")

    assert_equal "sess", @item.reload.session_id
    assert_equal "SMART", @item.aspsp_auth_method
  end

  test "complete_authorization writes the method even when a stale instance holds the same value" do
    @item.aspsp_auth_method = "BPERCARD"
    @item.save!
    stale = EnableBankingItem.find(@item.id)
    # Another callback stores its own method after this instance was loaded.
    @item.update_columns(aspsp_auth_method: "SMART")
    stale.stubs(:enable_banking_provider).returns(stub(create_session: { session_id: "card_sess", accounts: [] }))

    stale.complete_authorization(code: "code", auth_method: "BPERCARD")

    @item.reload
    assert_equal "card_sess", @item.session_id
    assert_equal "BPERCARD", @item.aspsp_auth_method
  end

  test "begin_authorization! with a blank auth method chooses automatically instead of reusing the stored one" do
    @item.aspsp_auth_method = "BPERCARD"
    @item.aspsp_name = "BPER Banca"
    @item.save!
    @item.stubs(:fetch_aspsp_data).returns(BPER_ASPSP.deep_dup.with_indifferent_access)
    provider = mock("provider")
    @item.stubs(:enable_banking_provider).returns(provider)
    provider.expects(:start_authorization)
            .with { |**kwargs| kwargs[:auth_method] == "SMART" }
            .returns(url: "https://api.enablebanking.com/auth/x", authorization_id: "auth_1")

    start = @item.begin_authorization!(redirect_url: "https://example.com/cb", state: "s", auth_method: "")

    assert_equal "SMART", start.auth_method
  end

  test "a failed authorization keeps the stored auth method" do
    @item.aspsp_auth_method = "BPERCARD"
    @item.aspsp_name = "BPER Banca"
    @item.save!
    @item.stubs(:fetch_aspsp_data).returns(BPER_ASPSP.deep_dup.with_indifferent_access)
    provider = mock("provider")
    @item.stubs(:enable_banking_provider).returns(provider)
    provider.expects(:start_authorization).raises(Provider::EnableBanking::EnableBankingError.new("rejected"))

    assert_raises(Provider::EnableBanking::EnableBankingError) do
      @item.begin_authorization!(redirect_url: "https://example.com/cb", state: "s", auth_method: "SMART")
    end

    assert_equal "BPERCARD", @item.reload.aspsp_auth_method
  end

  test "the picked auth method is sent and returned when ASPSP metadata is unavailable" do
    @item.save!
    @item.stubs(:fetch_aspsp_data).returns(nil)
    provider = mock("provider")
    @item.stubs(:enable_banking_provider).returns(provider)
    provider.expects(:start_authorization)
            .with { |**kwargs| kwargs[:auth_method] == "BPERCARD" }
            .returns(url: "https://api.enablebanking.com/auth/x", authorization_id: "auth_1")

    start = @item.begin_authorization!(redirect_url: "https://example.com/cb", state: "s", aspsp_name: "BPER Banca", auth_method: "BPERCARD")

    assert_equal "BPERCARD", start.auth_method
  end

  test "a method the ASPSP no longer offers is not sent when it exposes none" do
    @item.aspsp_auth_method = "GONE"
    @item.aspsp_name = "BPER Banca"
    @item.save!
    @item.stubs(:fetch_aspsp_data).returns(BPER_ASPSP.deep_dup.merge(auth_methods: []).with_indifferent_access)
    provider = mock("provider")
    @item.stubs(:enable_banking_provider).returns(provider)
    provider.expects(:start_authorization)
            .with { |**kwargs| kwargs[:auth_method].nil? }
            .returns(url: "https://api.enablebanking.com/auth/x", authorization_id: "auth_1")

    start = @item.begin_authorization!(redirect_url: "https://example.com/cb", state: "s")

    assert_nil start.auth_method
  end

  test "connection_source prefers a connection of the primary application" do
    family = families(:dylan_family)
    build = ->(app, created_at, session_id) do
      family.enable_banking_items.create!(name: app, country_code: "IT", application_id: app,
                                          client_certificate: "cert-#{app}", session_id: session_id,
                                          created_at: created_at)
    end
    primary_expired = build.call("app_a", 3.days.ago, nil)
    other_app = build.call("app_b", 2.days.ago, "session_b")
    primary_new = build.call("app_a", 1.day.ago, "session_a2")

    assert_equal primary_new, EnableBankingItem.connection_source([ primary_expired, other_app, primary_new ])
    assert_equal other_app, EnableBankingItem.connection_source([ primary_expired, other_app ])
    assert_nil EnableBankingItem.connection_source([ primary_expired ])
  end

  test "select_auth_method returns nil when every method is hidden" do
    aspsp = {
      auth_methods: [
        { name: "hidden_a", approach: "REDIRECT", hidden_method: true },
        { name: "hidden_b", approach: "DECOUPLED", hidden_method: true }
      ]
    }.with_indifferent_access

    # All methods hidden -> fall back to the ASPSP default rather than forcing one.
    assert_nil @item.send(:select_auth_method, aspsp, "personal")
  end

  test "reconcile_session_expiry! updates session_expires_at from access.valid_until" do
    @item.session_id = "sess"
    @item.session_expires_at = 1.day.from_now
    @item.save!
    new_expiry = 60.days.from_now.change(usec: 0)

    @item.reconcile_session_expiry!({ access: { valid_until: new_expiry.iso8601 } })

    assert_equal new_expiry.to_i, @item.reload.session_expires_at.to_i
  end

  test "reconcile_session_expiry! is a no-op when valid_until is missing" do
    @item.session_id = "sess"
    original = 1.day.from_now.change(usec: 0)
    @item.session_expires_at = original
    @item.save!

    @item.reconcile_session_expiry!({ access: {} })

    assert_equal original.to_i, @item.reload.session_expires_at.to_i
  end

  test "parse_session_expiry falls back to the configured consent_days when valid_until is missing" do
    original = Rails.configuration.x.enable_banking.consent_days
    Rails.configuration.x.enable_banking.consent_days = 120

    travel_to Time.zone.parse("2026-01-01 12:00:00") do
      expiry = @item.send(:parse_session_expiry, { access: {} })

      assert_equal 120.days.from_now.to_i, expiry.to_i
    end
  ensure
    Rails.configuration.x.enable_banking.consent_days = original
  end

  test "parse_session_expiry prefers the requested consent duration over the configured ceiling when valid_until is missing" do
    original = Rails.configuration.x.enable_banking.consent_days
    Rails.configuration.x.enable_banking.consent_days = 180

    travel_to Time.zone.parse("2026-01-01 12:00:00") do
      accepted_valid_until = 60.days.from_now
      @item.requested_consent_valid_until = accepted_valid_until

      expiry = @item.send(:parse_session_expiry, { access: {} })

      assert_equal accepted_valid_until.to_i, expiry.to_i
    end
  ensure
    Rails.configuration.x.enable_banking.consent_days = original
  end

  test "with_stale_psu_ip matches items whose session has expired" do
    expired = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Expired", country_code: "DE",
      application_id: "app", client_certificate: "cert",
      last_psu_ip: "1.2.3.4", session_id: "sess", session_expires_at: 1.day.ago
    )

    assert_includes EnableBankingItem.with_stale_psu_ip, expired
  end

  test "with_stale_psu_ip excludes items with a still-valid session" do
    active = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Active", country_code: "DE",
      application_id: "app", client_certificate: "cert",
      last_psu_ip: "1.2.3.4", session_id: "sess", session_expires_at: 1.day.from_now
    )

    assert_not_includes EnableBankingItem.with_stale_psu_ip, active
  end

  test "with_stale_psu_ip matches abandoned authorizations once the configured window elapses" do
    abandoned = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Abandoned", country_code: "DE",
      application_id: "app", client_certificate: "cert", last_psu_ip: "1.2.3.4"
    )
    abandoned.update_column(:updated_at, (Rails.configuration.x.enable_banking.consent_days + 1).days.ago)

    assert_includes EnableBankingItem.with_stale_psu_ip, abandoned
  end

  test "with_stale_psu_ip matches abandoned authorizations whose accepted consent duration has passed, even before the configured window elapses" do
    abandoned = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Abandoned short consent", country_code: "DE",
      application_id: "app", client_certificate: "cert", last_psu_ip: "1.2.3.4",
      requested_consent_valid_until: 1.day.ago
    )

    assert_includes EnableBankingItem.with_stale_psu_ip, abandoned
  end

  test "with_stale_psu_ip excludes abandoned authorizations whose accepted consent duration hasn't passed yet" do
    abandoned = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Abandoned still within consent", country_code: "DE",
      application_id: "app", client_certificate: "cert", last_psu_ip: "1.2.3.4",
      requested_consent_valid_until: 1.day.from_now
    )
    abandoned.update_column(:updated_at, (Rails.configuration.x.enable_banking.consent_days + 1).days.ago)

    assert_not_includes EnableBankingItem.with_stale_psu_ip, abandoned
  end

  test "with_stale_psu_ip excludes items without a stored last_psu_ip" do
    clean = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Clean", country_code: "DE",
      application_id: "app", client_certificate: "cert",
      session_id: "sess", session_expires_at: 1.day.ago
    )

    assert_not_includes EnableBankingItem.with_stale_psu_ip, clean
  end

  test "revoke_session clears last_psu_ip along with the session" do
    item = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Revoked", country_code: "DE",
      application_id: "app", client_certificate: "cert",
      last_psu_ip: "1.2.3.4", session_id: "sess", session_expires_at: 1.day.from_now,
      authorization_id: "auth"
    )
    provider = mock("enable_banking_provider")
    provider.expects(:delete_session).with(session_id: "sess")
    item.stubs(:enable_banking_provider).returns(provider)

    item.revoke_session
    item.reload

    assert_nil item.session_id
    assert_nil item.session_expires_at
    assert_nil item.authorization_id
    assert_nil item.last_psu_ip
  end

  test "revoke_session clears last_psu_ip even when the provider raises" do
    item = EnableBankingItem.create!(
      family: families(:dylan_family), name: "Revoked despite provider error", country_code: "DE",
      application_id: "app", client_certificate: "cert",
      last_psu_ip: "1.2.3.4", session_id: "sess", session_expires_at: 1.day.from_now,
      authorization_id: "auth"
    )
    provider = mock("enable_banking_provider")
    provider.expects(:delete_session).with(session_id: "sess")
      .raises(Provider::EnableBanking::EnableBankingError.new("boom"))
    item.stubs(:enable_banking_provider).returns(provider)

    item.revoke_session
    item.reload

    assert_nil item.session_id
    assert_nil item.session_expires_at
    assert_nil item.authorization_id
    assert_nil item.last_psu_ip
  end

  test "build_psu_headers sends a public PSU IP to a bank that requires it" do
    @item.aspsp_required_psu_headers = [ "Psu-Ip-Address" ]

    %w[81.2.3.4 2a00:1450:4001::1 64:ff9b::5102:304].each do |ip|
      @item.last_psu_ip = ip
      assert_equal({ "Psu-Ip-Address" => ip }, @item.build_psu_headers, ip)
    end
  end

  # A self-hosted instance reached over a LAN or VPN records the browser's own
  # address, which a bank rejects as an invalid PSU IP. Leaving the header out
  # is what the bank accepts.
  test "build_psu_headers leaves out a PSU IP that is not a public address" do
    @item.aspsp_required_psu_headers = [ "Psu-Ip-Address" ]

    {
      "192.168.1.20" => "a home LAN",
      "10.0.0.5" => "a private network",
      "172.17.0.1" => "the Docker bridge",
      "100.101.1.2" => "a carrier-grade NAT or Tailscale address",
      "127.0.0.1" => "loopback",
      "::1" => "IPv6 loopback",
      "fd12:3456::1" => "an IPv6 unique local address",
      "fe80::1" => "an IPv6 link-local address",
      "169.254.1.1" => "an IPv4 link-local address",
      "::ffff:100.64.0.1" => "a carrier-grade NAT address written as IPv6",
      "0.0.0.0" => "the unspecified address",
      "::" => "the IPv6 unspecified address",
      "198.18.0.1" => "a benchmarking address a VPN may assign",
      "192.0.0.8" => "an IETF protocol assignment",
      "192.0.2.1" => "a documentation address",
      "198.51.100.7" => "another documentation address",
      "203.0.113.5" => "a third documentation address",
      "224.0.0.1" => "a multicast address",
      "240.0.0.1" => "a reserved address",
      "255.255.255.255" => "the broadcast address",
      "100::1" => "an IPv6 discard-only address",
      "2001:2::1" => "an IPv6 benchmarking address",
      "64:ff9b:1::1" => "a local-use NAT64 address",
      "2001:db8::1" => "an IPv6 documentation address",
      "ff02::1" => "an IPv6 multicast address",
      "64:ff9b::c0a8:114" => "a home LAN address written as NAT64",
      "2002:c0a8:114::1" => "a home LAN address written as 6to4",
      "::c0a8:114" => "a home LAN address written as IPv4-compatible",
      "not-an-ip" => "an unparseable value"
    }.each do |ip, kind|
      @item.last_psu_ip = ip
      assert_equal({}, @item.build_psu_headers, kind)
    end
  end

  test "build_psu_headers sends nothing when the bank also requires a header it can't supply" do
    @item.aspsp_required_psu_headers = [ "Psu-Ip-Address", "Psu-User-Agent" ]
    @item.last_psu_ip = "81.2.3.4"

    assert_equal({}, @item.build_psu_headers)
  end

  test "an ignored account no longer needs setup" do
    @item.save!
    open_account = @item.enable_banking_accounts.create!(name: "Mine", uid: "hash_mine", currency: "EUR")
    @item.enable_banking_accounts.create!(name: "Theirs", uid: "hash_theirs", currency: "EUR").ignore!
    Sync.create!(syncable: @item)

    assert_equal 1, @item.unlinked_accounts_count
    assert_equal "0 synced, 1 need setup", @item.sync_status_summary

    open_account.ignore!
    assert_equal 0, @item.unlinked_accounts_count
    assert_equal "0 accounts synced", @item.sync_status_summary
  end

  test "re-authorizing refreshes only the session identifiers of an ignored account" do
    @item.save!
    ignored = @item.enable_banking_accounts.create!(name: "Theirs", uid: "hash_theirs", account_id: "uid_old", currency: "EUR")
    ignored.ignore!
    provider = mock("enable_banking_provider")
    provider.stubs(:create_session).returns(
      session_id: "sess_new",
      accounts: [
        { uid: "uid_theirs", identification_hash: "hash_theirs", identification_hashes: [ "hash_theirs", "hash_alt" ],
          currency: "EUR", name: "Renamed", iban: "FR7600001", balance: { amount: "10.00" } },
        { uid: "uid_mine", identification_hash: "hash_mine", currency: "EUR", name: "Mine" }
      ]
    )
    @item.stubs(:enable_banking_provider).returns(provider)

    assert_no_changes -> { ignored.reload.attributes.except("account_id", "identification_hashes", "updated_at") } do
      @item.complete_authorization(code: "code")
    end
    assert_equal "uid_theirs", ignored.account_id
    assert_equal [ "hash_theirs", "hash_alt" ], ignored.identification_hashes
    assert @item.enable_banking_accounts.exists?(uid: "hash_mine")
  end

  test "re-authorizing does not write back an account ignored after it was read" do
    @item.save!
    account = @item.enable_banking_accounts.create!(name: "Theirs", uid: "hash_theirs", account_id: "uid_old", currency: "EUR")
    stale = EnableBankingAccount.find(account.id)
    # Another request ignores the account after the re-authorization has read it.
    account.ignore!
    @item.enable_banking_accounts.stubs(:find_or_initialize_by).with(uid: "hash_theirs").returns(stale)
    @item.stubs(:enable_banking_provider).returns(stub(create_session: {
      session_id: "sess_new",
      accounts: [ { uid: "uid_new", identification_hash: "hash_theirs", currency: "EUR", name: "Renamed", iban: "FR7600001" } ]
    }))

    @item.complete_authorization(code: "code")

    account.reload
    assert account.ignored?
    assert_equal "Theirs", account.name
    assert_nil account.raw_payload
    assert_nil account.iban
    assert_equal "uid_new", account.account_id
  end
end
