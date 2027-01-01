require "test_helper"
require "concurrent"

class UserTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  uses_transaction :test_first_user_role_lock_makes_concurrent_family_creators_deterministic,
    :test_concurrent_MFA_password_confirmations_share_one_limit,
    :"test_verify_otp?_claim_otp_time_step!_lets_only_one_of_two_racing_connections_claim_a_step"

  def setup
    @user = users(:family_admin)
  end

  def teardown
    clear_enqueued_jobs
    clear_performed_jobs
  end

  test "skipping onboarding saves the country, its currency and the page's language, and nothing about AI" do
    user = User.create!(family: Family.create!, email: "new@example.com", password: "Password1!", role: :admin)

    assert_no_changes -> { user.reload.slice(:ai_enabled, :preferences, :first_name) } do
      I18n.with_locale(:de) { user.skip_onboarding!(country: "AU") }
    end

    assert_equal [ "AU", "AUD", "de" ], user.family.reload.values_at(:country, :currency, :locale)
    assert user.onboarded? && user.set_onboarding_preferences_at && user.set_onboarding_goals_at
  end

  test "skipping onboarding with an unknown country keeps the stored one and uses its currency" do
    [ nil, "", "XX", "au" ].each_with_index do |country, i|
      user = User.create!(family: Family.create!(country: "CA"), email: "new-#{i}@example.com", password: "Password1!", role: :admin)
      user.skip_onboarding!(country: country)

      assert_equal %w[CA CAD], user.family.reload.values_at(:country, :currency)
    end
  end

  test "skipping onboarding sets the country's date format, unless one was already chosen" do
    new_user = ->(**attributes) { User.create!(family: Family.create!(date_format: "%m-%d-%Y"), email: "skip-#{SecureRandom.hex(4)}@example.com", password: user_password_test, role: :admin, **attributes) }

    fresh, chosen = new_user.call, new_user.call(set_onboarding_preferences_at: 1.day.ago)
    [ fresh, chosen ].each { |user| user.skip_onboarding!(country: "AU") }

    assert_equal "%d/%m/%Y", fresh.family.reload.date_format
    assert_equal "%m-%d-%Y", chosen.family.reload.date_format
  end

  test "skipping onboarding does not blank a saved name or accept an unknown kind of family" do
    family = Family.create!(name: "Example", moniker: "Group")
    user = User.create!(family: family, email: "new@example.com", password: "Password1!", role: :admin, first_name: "Ana", last_name: "Silva")

    user.skip_onboarding!(country: "AU", family_name: " ", moniker: "Made up", first_name: "", last_name: nil)

    assert_equal %w[Example Group], family.reload.values_at(:name, :moniker)
    assert_equal %w[Ana Silva], user.reload.values_at(:first_name, :last_name)
  end

  test "skipping onboarding lets only an admin choose the kind of family" do
    { member: "Family", admin: "Group" }.each do |role, moniker|
      user = User.create!(family: Family.create!(country: "US"), email: "#{role}@example.com", password: "Password1!", role: role)

      user.skip_onboarding!(country: "AU", family_name: "Chess Club", moniker: "Group")

      assert_equal [ "AU", "Chess Club", moniker ], user.family.reload.values_at(:country, :name, :moniker)
    end
  end

  test "skipping onboarding keeps a currency already chosen on the preferences step" do
    family = Family.create!(country: "US", currency: "NZD", locale: "fr")
    chosen_at = 1.hour.ago.floor
    user = User.create!(family: family, email: "new@example.com", password: "Password1!", role: :admin, set_onboarding_preferences_at: chosen_at)

    user.skip_onboarding!(country: "AU")

    assert_equal %w[AU NZD fr], family.reload.values_at(:country, :currency, :locale)
    assert user.reload.onboarded?
    assert_equal chosen_at, user.set_onboarding_preferences_at
  end

  test "skipping onboarding keeps a currency saved in another tab after this user was loaded" do
    family = Family.create!(country: "US", currency: "USD", locale: "en")
    user = family.users.create!(email: "two-tabs@example.com", password: user_password_test)
    assert_nil user.set_onboarding_preferences_at
    assert_equal "USD", user.family.currency

    User.find(user.id).update!(set_onboarding_preferences_at: Time.current, family_attributes: { currency: "NZD", locale: "fr" })
    user.skip_onboarding!(country: "AU")

    assert_equal %w[AU NZD fr], family.reload.values_at(:country, :currency, :locale)
  end

  test "skipping onboarding changes nothing once setup was finished in another tab" do
    family = Family.create!(country: "US", currency: "USD", locale: "en")
    user = family.users.create!(email: "two-tabs@example.com", password: user_password_test)
    assert_not user.onboarded?

    User.find(user.id).update!(onboarded_at: 1.minute.ago, family_attributes: { country: "NZ", name: "Smith" })

    assert_no_changes -> { [ User.find(user.id).attributes, Family.find(family.id).attributes ] } do
      assert_not user.skip_onboarding!(country: "AU", family_name: "Old name")
    end
  end

  test "skipping onboarding changes nothing once the user was moved to another family" do
    old, new = Array.new(2) { Family.create!(country: "US", currency: "USD", locale: "en") }
    user = old.users.create!(email: "moved@example.com", password: user_password_test)
    assert_equal old, user.family

    User.find(user.id).update!(family: new)

    assert_no_changes -> { [ User.find(user.id).attributes, old.reload.attributes, new.reload.attributes ] } do
      assert_not user.skip_onboarding!(country: "AU")
    end
  end

  test "skipping onboarding locks the family first, without holding up an account being added" do
    family = Family.create!(country: "US", currency: "USD", locale: "en")
    user = family.users.create!(email: "locks@example.com", password: user_password_test)

    locks = capture_sql_queries { user.skip_onboarding!(country: "AU") }.grep(/FOR (NO KEY )?UPDATE/)

    assert_match(/FROM "families".*FOR NO KEY UPDATE/, locks.first)
    assert_match(/FROM "users".*FOR UPDATE/, locks.second)
  end

  test "skipping onboarding leaves a family with someone else in it alone" do
    %i[member admin].each do |role|
      user = User.create!(family: @user.family, email: "joined-#{role}@example.com", password: "Password1!", role: role)

      assert_no_changes -> { @user.family.reload.attributes.except("updated_at") } do
        user.skip_onboarding!(country: "AU", family_name: "Mine", moniker: "Group", first_name: "Ana")
      end
      assert_equal "Ana", user.reload.first_name
      assert user.reload.onboarded?
    end
  end

  # A sign-up in the mobile app never sees the setup screens.
  test "skipping onboarding keeps the currency of a family that already has accounts" do
    family = Family.create!
    user = User.create!(family: family, email: "new@example.com", password: "Password1!", role: :admin)
    family.accounts.create!(name: "Checking", balance: 100, currency: "USD", accountable: Depository.new, owner: user)

    user.skip_onboarding!(country: "AU")

    assert_equal %w[AU USD en], family.reload.values_at(:country, :currency, :locale)
    assert user.reload.onboarded?
  end

  test "onboarding answers keep only known tools and make nothing yet exclusive" do
    user = users(:family_admin)

    user.save_onboarding_tools_and_ai(tools: %w[ynab made_up], other_tool: "Ignored", ai_mode: "builtin")
    assert_equal [ "ynab" ], user.onboarding_tools
    assert_nil user.onboarding_other_tool

    user.save_onboarding_tools_and_ai(tools: %w[nothing_yet ynab other], other_tool: "Sheets", ai_mode: "none")
    assert_equal [ "nothing_yet" ], user.reload.onboarding_tools
    assert_nil user.onboarding_other_tool
  end

  test "onboarding keeps the other tool only when other is chosen, trimmed and capped" do
    user = users(:family_admin)

    user.save_onboarding_tools_and_ai(tools: %w[other], other_tool: "  #{"x" * 100}  ", ai_mode: "none")
    assert_equal "x" * User::ONBOARDING_OTHER_TOOL_MAX_LENGTH, user.reload.onboarding_other_tool
  end

  test "onboarding AI mode drives ai_enabled and falls back to no AI" do
    user = users(:family_admin)

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "builtin")
    assert user.reload.ai_enabled

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "made_up")
    assert_equal "none", user.reload.onboarding_ai_mode
    assert_not user.ai_enabled
  end

  test "without a saved answer the AI choice reflects the current switch" do
    user = users(:family_admin)

    user.update!(ai_enabled: true)
    assert_equal "builtin", user.onboarding_ai_mode

    user.update!(ai_enabled: false)
    assert_equal "none", user.onboarding_ai_mode
  end

  test "a saved AI answer gives way when the switch changed since" do
    user = users(:family_admin)
    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "builtin")

    user.update!(ai_enabled: false)
    assert_equal "none", user.onboarding_ai_mode

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "external")
    assert user.reload.ai_enabled
    assert_equal "external", user.onboarding_ai_mode

    user.update!(ai_enabled: false)
    assert_equal "none", user.onboarding_ai_mode
  end

  test "an untouched AI choice leaves a switch changed after the page rendered" do
    user = users(:family_admin)
    user.update!(ai_enabled: false)

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "builtin", rendered_ai_mode: "builtin")
    assert_not user.reload.ai_enabled

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "builtin", rendered_ai_mode: "none")
    assert user.reload.ai_enabled
  end

  test "external onboarding enables admin consent without changing the household backend" do
    user = users(:family_admin)
    user.family.users.where(role: %w[admin super_admin]).update_all(ai_enabled: false)
    user.reload
    original_type = user.family.assistant_type
    assert_not user.family.ai_consented?

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "external", rendered_ai_mode: "none")

    assert user.reload.ai_enabled
    assert_equal "external", user.onboarding_ai_mode
    assert user.family.ai_consented?
    assert_equal original_type, user.family.reload.assistant_type
  end

  test "untouched external onboarding preserves a later opt out and explicit selection enables AI" do
    user = users(:family_admin)
    user.update!(ai_enabled: false)

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "external", rendered_ai_mode: "external")
    assert_not user.reload.ai_enabled
    assert_equal "none", user.onboarding_ai_mode

    user.save_onboarding_tools_and_ai(tools: [], other_tool: nil, ai_mode: "external", rendered_ai_mode: "none")
    assert user.reload.ai_enabled
    assert_equal "external", user.onboarding_ai_mode
  end

  test "guests keep AI on and aren't asked about it" do
    guest = users(:intro_user)

    guest.save_onboarding_tools_and_ai(tools: %w[ynab], other_tool: nil, ai_mode: "none")
    guest.reload
    assert guest.ai_enabled
    assert_nil guest.preferences["onboarding_ai_mode"]
    assert_equal [ "ynab" ], guest.onboarding_tools
  end

  test "onboarding answers don't touch other preferences" do
    user = users(:family_admin)
    user.update_show_balance_updates(false)

    user.save_onboarding_tools_and_ai(tools: %w[ynab], other_tool: nil, ai_mode: "none")
    assert_not user.reload.show_balance_updates?
  end

  test "should be valid" do
    assert @user.valid?, @user.errors.full_messages.to_sentence
  end

  test "every new password must meet the complexity rules" do
    @user.password = "password"
    assert_not @user.valid?
    assert_equal %i[missing_case missing_number missing_special], @user.errors.details[:password].map { |detail| detail[:error] }

    @user.password = "NewSecure1!"
    assert @user.valid?, @user.errors.full_messages.to_sentence
  end

  test "a stored password is not re-checked when other attributes change" do
    user = User.find(@user.id)
    user.first_name = "Renamed"

    assert user.valid?, user.errors.full_messages.to_sentence
  end

  test "a new password longer than 72 bytes is rejected" do
    @user.password = "Aa1!" + "a" * 69

    assert_not @user.valid?
    assert_equal [ :too_long ], @user.errors.details[:password].map { |detail| detail[:error] }
    assert_match(/maximum is 72 bytes/, @user.errors.full_messages.to_sentence)

    @user.password = "Aa1!" + "a" * 68
    assert @user.valid?, @user.errors.full_messages.to_sentence
  end

  test "find_by_email_with_legacy_fallback matches encrypted and legacy plaintext email rows" do
    assert_equal @user, User.find_by_email_with_legacy_fallback(" #{@user.email.upcase} ")

    email = store_legacy_plaintext_email(@user)

    assert_equal @user, User.find_by_email_with_legacy_fallback(email.upcase)
    assert_nil User.find_by_email_with_legacy_fallback("")
    assert_nil User.find_by_email_with_legacy_fallback("missing@example.com")
  end

  test "authenticate_by_email checks the password for legacy plaintext email rows" do
    email = store_legacy_plaintext_email(@user)

    assert_equal @user, User.authenticate_by_email(email: email, password: user_password_test)
    assert_nil User.authenticate_by_email(email: email, password: "wrong")
    assert_nil User.authenticate_by_email(email: "missing@example.com", password: user_password_test)
  end

  test "authenticate_by_email uses authenticate_by for encrypted rows and unknown emails" do
    User.expects(:authenticate_by).with(email: @user.email, password: "wrong").returns(nil)
    assert_nil User.authenticate_by_email(email: @user.email, password: "wrong")

    User.expects(:authenticate_by).with(email: "missing@example.com", password: "x").returns(nil)
    assert_nil User.authenticate_by_email(email: "missing@example.com", password: "x")
  end

  test "find_by_email_with_legacy_fallback does not match a row by its stored ciphertext" do
    ciphertext = User.connection.select_value(
      User.sanitize_sql([ "SELECT email FROM users WHERE id = ?", @user.id ])
    )

    assert_nil User.find_by_email_with_legacy_fallback(ciphertext)
    assert_nil User.authenticate_by_email(email: ciphertext, password: user_password_test)
  end

  test "ambiguous email lookups do not select either family" do
    skip "Encryption not configured" unless User.encryption_ready?

    email = store_legacy_plaintext_email(users(:empty), @user.email)
    assert_nil User.find_by_email_with_legacy_fallback(" #{email.upcase} ")
    assert_nil User.authenticate_by_email(email: email, password: user_password_test)
  end

  test "changing an email cannot claim another family's legacy address" do
    email = store_legacy_plaintext_email(users(:empty))
    assert_not @user.update(email: " #{email.upcase} ")
    assert @user.errors.of_kind?(:email, :taken)
  end

  test "email uniqueness covers legacy plaintext email rows" do
    email = store_legacy_plaintext_email(@user)

    duplicate = User.new(
      family: @user.family,
      email: " #{email.upcase} ",
      password: user_password_test,
      password_confirmation: user_password_test
    )

    assert_not duplicate.valid?
    assert duplicate.errors.of_kind?(:email, :taken)
  end

  test "a legacy plaintext email row stays valid on its own" do
    store_legacy_plaintext_email(@user)

    assert User.find(@user.id).valid?
  end

  test "authenticate_by_email rejects a blank password for legacy plaintext email rows" do
    email = store_legacy_plaintext_email(@user)
    @user.update_column(:password_digest, BCrypt::Password.create(""))

    assert_nil User.authenticate_by_email(email: email, password: "")
    assert_nil User.authenticate_by_email(email: email, password: nil)
  end

  test "authenticate_by_email accepts a whitespace-only password like authenticate_by" do
    email = store_legacy_plaintext_email(@user)
    @user.update_column(:password_digest, BCrypt::Password.create("        "))

    assert_equal @user, User.authenticate_by_email(email: email, password: "        ")
  end

  # email
  test "email must be present" do
    potential_user = User.new(
      email: "david@davidbowie.com",
      password_digest: BCrypt::Password.create("password"),
      first_name: "David",
      last_name: "Bowie"
    )
    potential_user.email = "     "
    assert_not potential_user.valid?
  end

  test "has email address" do
    assert_equal "bob@bobdylan.com", @user.email
  end

  test "can update email" do
    @user.update(email: "new_email@example.com")
    assert_equal "new_email@example.com", @user.email
  end

  test "email addresses must be unique" do
    duplicate_user = @user.dup
    duplicate_user.email = @user.email.upcase
    @user.save
    assert_not duplicate_user.valid?
  end

  test "email address is normalized" do
    @user.update!(email: " UNIQUE-User@ExAMPle.CoM ")
    assert_equal "unique-user@example.com", @user.reload.email
  end

  test "display name" do
    user = User.new(email: "user@example.com")
    assert_equal "user@example.com", user.display_name
    user.first_name = "Bob"
    assert_equal "Bob", user.display_name
    user.last_name = "Dylan"
    assert_equal "Bob Dylan", user.display_name
  end

  test "initial" do
    user = User.new(email: "user@example.com")
    assert_equal "U", user.initial
    user.first_name = "Bob"
    assert_equal "B", user.initial
    user.first_name = nil
    user.last_name = "Dylan"
    assert_equal "D", user.initial
  end

  test "family validation label uses localized default moniker" do
    I18n.with_locale(:es) do
      Current.stubs(:family).returns(nil)
      user = User.new(email: "missing-family@example.com", password: user_password_test)

      assert_not user.valid?
      assert_includes user.errors.full_messages, "Familia debe existir"
    end
  end

  test "family validation label uses current family moniker" do
    family = families(:dylan_family)
    family.update!(moniker: "Group")

    I18n.with_locale(:es) do
      Current.stubs(:family).returns(family)
      user = User.new(email: "missing-group@example.com", password: user_password_test)

      assert_not user.valid?
      assert_includes user.errors.full_messages, "Grupo debe existir"
    end
  end

  test "family attribute labels use requested locale for current family moniker" do
    family = families(:dylan_family)
    family.update!(moniker: "Group")
    Current.stubs(:family).returns(family)

    I18n.with_locale(:en) do
      assert_equal "Grupo", User.human_attribute_name(:family, locale: :es)
      assert_equal "Grupo", User.human_attribute_name(:family_id, locale: :es)
    end
  end

  test "family validation label renders in every supported locale" do
    family = families(:dylan_family)
    family.update!(moniker: "Group")
    Current.stubs(:family).returns(family)

    LanguagesHelper::SUPPORTED_LOCALES.each do |locale|
      I18n.with_locale(locale) do
        user = User.new(email: "missing-family-#{locale.parameterize}@example.com", password: user_password_test)
        family_label = User.human_attribute_name(:family, locale: locale)
        family_id_label = User.human_attribute_name(:family_id, locale: locale)

        assert_not user.valid?
        assert_includes user.errors.full_messages_for(:family).to_sentence,
                        family_label,
                        "expected family error to include moniker label for #{locale}"
        assert_equal family_label, family_id_label
      end
    end
  end

  test "names are normalized" do
    @user.update!(first_name: "", last_name: "")
    assert_nil @user.first_name
    assert_nil @user.last_name

    @user.update!(first_name: " Bob ", last_name: " Dylan ")
    assert_equal "Bob", @user.first_name
    assert_equal "Dylan", @user.last_name
  end

  # MFA Tests
  test "concurrent MFA password confirmations share one limit" do
    user = users(:family_member)
    failures = SecurityAuditLog.for_user(user).by_event("mfa_password_failed")
    assert_empty failures
    latch = Concurrent::CountDownLatch.new(User::MFA_PASSWORD_ATTEMPTS)
    workers = User::MFA_PASSWORD_ATTEMPTS.times.map do
      instance = User.find(user.id)
      Thread.new do
        # Wait before checking out a connection so the barrier also works
        # with a pool smaller than the number of submissions.
        latch.count_down
        raise "MFA workers did not start" unless latch.wait(10)
        User.connection_pool.with_connection do
          instance.confirm_mfa_password("wrong", request: ActionDispatch::TestRequest.create, actor: instance)
        end
      end
    end

    assert_equal User::MFA_PASSWORD_ATTEMPTS, workers.map(&:value).count(:invalid)
    assert_equal User::MFA_PASSWORD_ATTEMPTS, failures.reload.size
    travel 2.minutes
    user.expects(:authenticate).never
    assert_instance_of User::MfaPasswordWindow, user.confirm_mfa_password(user_password_test, request: ActionDispatch::TestRequest.create, actor: user)
  ensure
    workers&.each(&:join)
    failures.delete_all if workers
  end

  test "MFA failures expire individually and a correct password clears the remaining failures" do
    freeze_time
    request = ActionDispatch::TestRequest.create
    assert_equal :invalid, @user.confirm_mfa_password("wrong", request: request, actor: @user)
    travel 10.minutes
    9.times { assert_equal :invalid, @user.confirm_mfa_password("wrong", request: request, actor: @user) }
    limit = @user.confirm_mfa_password(user_password_test, request: request, actor: @user)
    assert_equal 300, limit.retry_after

    travel 5.minutes
    assert_equal :invalid, @user.confirm_mfa_password("wrong", request: request, actor: @user)
    limit = @user.confirm_mfa_password(user_password_test, request: request, actor: @user)
    assert_equal 600, limit.retry_after

    travel 10.minutes
    assert_equal :accepted, @user.confirm_mfa_password(user_password_test, request: request, actor: @user)
    10.times { assert_equal :invalid, @user.confirm_mfa_password("wrong", request: request, actor: @user) }
  end

  test "setup_mfa! generates required fields" do
    user = users(:family_member)
    user.setup_mfa!

    assert user.otp_secret.present?
    assert_not user.otp_required?
    assert_empty user.otp_backup_codes
  end

  test "enable_mfa! enables MFA and generates backup codes" do
    user = users(:family_member)
    user.setup_mfa!
    backup_codes = user.enable_mfa!

    assert user.otp_required?
    assert_equal 8, backup_codes.length
    assert backup_codes.all? { |code| code.match?(/\A[0-9a-f]{16}\z/) }
    assert_equal 8, user.otp_backup_codes.length
    assert user.otp_backup_codes.all? { |code| code.start_with?("$2") }
    assert_empty backup_codes & user.otp_backup_codes
  end

  test "enable_mfa! requires an OTP secret" do
    user = users(:family_member)
    user.setup_mfa!
    user.update_column(:otp_secret, nil)

    assert_raises(ArgumentError) { user.enable_mfa! }
    assert_not user.reload.otp_required?
    assert_empty user.otp_backup_codes
  end

  test "disable_mfa! removes all MFA data" do
    user = users(:family_member)
    user.setup_mfa!
    user.enable_mfa!
    user.webauthn_credentials.create!(
      nickname: "YubiKey",
      credential_id: "credential-id",
      public_key: "public-key"
    )

    user.disable_mfa!

    assert_nil user.otp_secret
    assert_not user.otp_required?
    assert_empty user.otp_backup_codes
    assert_empty user.webauthn_credentials
  end

  test "ensure_webauthn_id! generates a stable credential user handle" do
    user = users(:family_member)
    assert_nil user.webauthn_id

    webauthn_id = user.ensure_webauthn_id!

    assert webauthn_id.present?
    assert_equal webauthn_id, user.reload.ensure_webauthn_id!
  end

  test "webauthn_enabled? requires MFA and at least one credential" do
    user = users(:family_member)
    assert_not user.webauthn_enabled?

    user.setup_mfa!
    user.enable_mfa!
    assert_not user.webauthn_enabled?

    user.webauthn_credentials.create!(
      nickname: "Touch ID",
      credential_id: "touch-id-credential",
      public_key: "public-key"
    )

    assert user.webauthn_enabled?
  end

  test "verify_otp? validates TOTP codes" do
    user = users(:family_member)
    user.setup_mfa!

    totp = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances")
    valid_code = totp.now

    assert user.verify_otp?(valid_code)
    assert_not user.verify_otp?("invalid")
    assert_not user.verify_otp?("123456")
  end

  # A code stays valid for its whole time step (and the 15s drift window), so
  # without this anyone who saw it could sign in with it a second time.
  test "verify_otp? accepts a TOTP code only once" do
    user = users(:family_member)
    user.setup_mfa!
    code = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances").now

    assert user.verify_otp?(code)
    assert_not user.verify_otp?(code)
    assert_not User.find(user.id).verify_otp?(code), "a freshly loaded user must reject it too"
  end

  test "otp_code_status answers like verify_otp without spending the code" do
    user = users(:family_member)
    user.setup_mfa!
    backup_code = user.enable_mfa!.first

    travel_to Time.zone.parse("2026-10-07 12:00:10") do
      code = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances").now

      assert_equal :accepted, user.otp_code_status(code)
      assert_equal :accepted, user.otp_code_status(code), "checking must not claim the time step"
      assert_equal :accepted, user.otp_code_status(backup_code)
      assert_equal :accepted, user.otp_code_status(backup_code), "checking must not consume the backup code"
      assert_equal :invalid, user.otp_code_status("000000")
      assert_equal :invalid, user.otp_code_status(nil)

      assert_equal :accepted, user.verify_otp(code)
      assert_equal :replayed, user.otp_code_status(code)
      assert_equal :accepted, user.verify_otp(backup_code)
      assert_equal :invalid, user.otp_code_status(backup_code)
    end
  end

  test "verify_otp? accepts the next time step's code after one was used" do
    user = users(:family_member)
    user.setup_mfa!
    totp = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances")

    travel_to Time.zone.at(1_800_000_000) do
      assert user.verify_otp?(totp.now)
    end

    travel_to Time.zone.at(1_800_000_000 + totp.interval) do
      assert user.verify_otp?(totp.now)
      assert_not user.verify_otp?(totp.at(1_800_000_000)), "an earlier step stays rejected"
    end
  end

  # Two sign-in requests with the same code, both loaded before either records it.
  test "verify_otp? lets only one of two concurrent uses of a code through" do
    user = users(:family_member)
    user.setup_mfa!
    code = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances").now
    first = User.find(user.id)
    second = User.find(user.id)

    assert first.verify_otp?(code)
    assert_not second.verify_otp?(code)
  end

  # The test above checks two stale instances one after another. The gap
  # between "verify" and "claim" is too small for real threads to land inside
  # reliably, so it would not catch a regression that drops the conditional
  # UPDATE in claim_otp_time_step! for an unconditional one: two connections
  # racing the same claim on real, separately loaded (stale) instances must
  # still let only one through, because Postgres serializes the two UPDATEs
  # on the same row and the loser's WHERE no longer matches.
  test "verify_otp? claim_otp_time_step! lets only one of two racing connections claim a step" do
    user = users(:family_member)
    user.setup_mfa!
    totp = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances")
    now = Time.current
    time_step = totp.verify(totp.at(now), at: now)

    first = User.find(user.id)
    second = User.find(user.id)
    latch = Concurrent::CountDownLatch.new(2)

    results = [ first, second ].map do |instance|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          latch.count_down
          latch.wait(5)
          instance.send(:claim_otp_time_step!, time_step)
        end
      end
    end.map(&:value)

    assert_equal 1, results.count(true), "exactly one racing connection should claim the step"
    assert_not_nil user.reload.otp_last_used_at
  end

  test "verify_otp tells a replayed code apart from an invalid one" do
    user = users(:family_member)
    user.setup_mfa!
    code = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances").now

    assert_equal :accepted, user.verify_otp(code)
    assert_equal :replayed, user.verify_otp(code)
    assert_equal :replayed, User.find(user.id).verify_otp(code), "a freshly loaded user must see the replay too"
    assert_equal :invalid, user.verify_otp("invalid")
    assert_equal :invalid, user.verify_otp("123456")
  end

  # A claim carried by a stale instance must not mark a time step as used on
  # a factor enrolled after the secret changed underneath it.
  test "verify_otp? claim_otp_time_step! does not claim across a replaced secret" do
    user = users(:family_member)
    user.setup_mfa!
    totp = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances")
    now = Time.current
    time_step = totp.verify(totp.at(now), at: now)
    stale = User.find(user.id)

    user.disable_mfa!
    user.setup_mfa!

    assert_not stale.send(:claim_otp_time_step!, time_step)
    assert_nil user.reload.otp_last_used_at, "the new factor must not inherit the old claim"
  end

  test "setting up or disabling MFA forgets the last used time step" do
    user = users(:family_member)
    user.setup_mfa!
    assert user.verify_otp?(ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances").now)
    assert_not_nil user.reload.otp_last_used_at

    user.setup_mfa!
    assert_nil user.reload.otp_last_used_at

    assert user.verify_otp?(ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances").now)
    user.disable_mfa!
    assert_nil user.reload.otp_last_used_at
  end

  test "verify_otp? does not check backup code digests for normal TOTP input" do
    user = users(:family_member)
    user.setup_mfa!
    user.enable_mfa!
    valid_code = ROTP::TOTP.new(user.otp_secret, issuer: "Sure Finances").now

    BCrypt::Password.expects(:new).never

    assert user.verify_otp?(valid_code)
  end

  test "verify_otp? fast rejects non-backup-code input before digest checks" do
    user = users(:family_member)
    user.setup_mfa!
    user.enable_mfa!

    BCrypt::Password.expects(:new).never

    assert_not user.verify_otp?("not-a-backup-code")
  end

  test "verify_otp? rejects unmatched legacy-shaped backup input" do
    user = users(:family_member)
    user.setup_mfa!
    user.enable_mfa!

    assert_not user.verify_otp?("deadbeef")
  end

  test "verify_otp? accepts backup codes" do
    user = users(:family_member)
    user.setup_mfa!
    backup_codes = user.enable_mfa!

    backup_code = backup_codes.first
    matching_digest = user.otp_backup_codes.find { |digest| BCrypt::Password.new(digest).is_password?(backup_code) }
    assert_not_nil matching_digest

    assert user.verify_otp?(backup_code)

    # Backup code should be consumed
    assert_equal 7, user.otp_backup_codes.length
    assert_not_includes user.otp_backup_codes, matching_digest

    # Used backup code should not work again
    assert_not user.verify_otp?(backup_code)
  end

  test "verify_otp? reloads backup codes while consuming under lock" do
    user = users(:family_member)
    user.setup_mfa!
    backup_code = user.enable_mfa!.first
    stale_user = User.find(user.id)

    user.update!(otp_backup_codes: [])

    assert_not stale_user.verify_otp?(backup_code)
    assert_empty stale_user.reload.otp_backup_codes
  end

  test "verify_otp? accepts and consumes legacy plaintext backup codes once" do
    user = users(:family_member)
    user.setup_mfa!
    user.update!(otp_required: true, otp_backup_codes: [ "deadbeef" ])

    assert user.verify_otp?("deadbeef")

    assert_empty user.reload.otp_backup_codes
    assert_not user.verify_otp?("deadbeef")
  end

  test "verify_otp? accepts and consumes migrated legacy backup code digests" do
    user = users(:family_member)
    user.setup_mfa!
    user.update!(
      otp_required: true,
      otp_backup_codes: [ BCrypt::Password.create("deadbeef", cost: BCrypt::Engine::MIN_COST).to_s ]
    )

    assert user.verify_otp?("deadbeef")

    assert_empty user.reload.otp_backup_codes
    assert_not user.verify_otp?("deadbeef")
  end

  test "provisioning_uri generates correct URI" do
    user = users(:family_member)
    user.setup_mfa!

    assert_match %r{otpauth://totp/}, user.provisioning_uri
    assert_match %r{secret=#{user.otp_secret}}, user.provisioning_uri
    assert_match %r{issuer=Sure}, user.provisioning_uri
  end

  test "ai_available? returns true when openai access token set in settings" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    previous = Setting.openai_access_token
    with_env_overrides OPENAI_ACCESS_TOKEN: nil, EXTERNAL_ASSISTANT_URL: nil, EXTERNAL_ASSISTANT_TOKEN: nil, EXTERNAL_ASSISTANT_MODEL: nil do
      Setting.openai_access_token = nil
      assert_not @user.ai_available?

      Setting.openai_access_token = "token"
      assert @user.ai_available?
    end
  ensure
    Setting.openai_access_token = previous
  end

  test "ai_available? returns true when external assistant is configured and family type is external" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    previous = Setting.openai_access_token
    @user.family.update!(assistant_type: "external")
    with_env_overrides OPENAI_ACCESS_TOKEN: nil, EXTERNAL_ASSISTANT_URL: "http://localhost:18789/v1/chat", EXTERNAL_ASSISTANT_TOKEN: "test-token", EXTERNAL_ASSISTANT_MODEL: "openclaw/main" do
      Setting.openai_access_token = nil
      assert @user.ai_available?
    end
  ensure
    Setting.openai_access_token = previous
    @user.family.update!(assistant_type: "builtin")
  end

  test "ai_available? returns false when external assistant is configured but family type is builtin" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    previous = Setting.openai_access_token
    with_env_overrides OPENAI_ACCESS_TOKEN: nil, EXTERNAL_ASSISTANT_URL: "http://localhost:18789/v1/chat", EXTERNAL_ASSISTANT_TOKEN: "test-token", EXTERNAL_ASSISTANT_MODEL: "openclaw/main" do
      Setting.openai_access_token = nil
      assert_not @user.ai_available?
    end
  ensure
    Setting.openai_access_token = previous
  end

  test "ai_available? returns false when external assistant is configured but user is not in allowlist" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    previous = Setting.openai_access_token
    @user.family.update!(assistant_type: "external")
    with_env_overrides OPENAI_ACCESS_TOKEN: nil, EXTERNAL_ASSISTANT_URL: "http://localhost:18789/v1/chat", EXTERNAL_ASSISTANT_TOKEN: "test-token", EXTERNAL_ASSISTANT_MODEL: "openclaw/main", EXTERNAL_ASSISTANT_ALLOWED_EMAILS: "other@example.com" do
      Setting.openai_access_token = nil
      assert_not @user.ai_available?
    end
  ensure
    Setting.openai_access_token = previous
    @user.family.update!(assistant_type: "builtin")
  end

  test "ai_available? is false when the assistant type is mcp_only, even with a provider configured" do
    previous = Setting.openai_access_token
    @user.family.update!(assistant_type: "mcp_only")
    with_env_overrides OPENAI_ACCESS_TOKEN: nil do
      Setting.openai_access_token = "token"

      Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
      assert_not @user.ai_available?
      assert_not @user.ai_enabled?

      Rails.application.config.app_mode.stubs(:self_hosted?).returns(false)
      assert_not @user.ai_available?
    end
  ensure
    Setting.openai_access_token = previous
  end

  test "ASSISTANT_TYPE=mcp_only overrides the family assistant type" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    @user.family.update!(assistant_type: "external")
    with_env_overrides ASSISTANT_TYPE: "mcp_only", EXTERNAL_ASSISTANT_URL: "http://localhost:18789/v1/chat", EXTERNAL_ASSISTANT_TOKEN: "test-token", EXTERNAL_ASSISTANT_MODEL: "openclaw/main" do
      assert_not @user.ai_available?
      assert_not @user.family.assistant_enabled?
    end
  end

  test "intro layout collapses sidebars and enables ai" do
    user = User.new(
      family: families(:empty),
      email: "intro-new@example.com",
      password: "Password1!",
      password_confirmation: "Password1!",
      role: :guest,
      ui_layout: :intro
    )

    assert user.save, user.errors.full_messages.to_sentence
    assert user.ui_layout_intro?
    assert_not user.show_sidebar?
    assert_not user.show_ai_sidebar?
    assert user.ai_enabled?
  end

  test "non-guest role cannot persist intro layout" do
    user = User.new(
      family: families(:empty),
      email: "dashboard-only@example.com",
      password: "Password1!",
      password_confirmation: "Password1!",
      role: :member,
      ui_layout: :intro
    )

    assert user.save, user.errors.full_messages.to_sentence
    assert user.ui_layout_dashboard?
  end

  test "upgrading guest role restores dashboard layout defaults" do
    user = users(:intro_user)
    user.update!(role: :member)
    user.reload

    assert user.ui_layout_dashboard?
    assert user.show_sidebar?
    assert user.show_ai_sidebar?
  end

  test "new member defaults show_ai_sidebar to false when AI is not available" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    previous = Setting.openai_access_token
    with_env_overrides OPENAI_ACCESS_TOKEN: nil, EXTERNAL_ASSISTANT_URL: nil, EXTERNAL_ASSISTANT_TOKEN: nil, EXTERNAL_ASSISTANT_MODEL: nil do
      Setting.openai_access_token = nil
      user = User.new(
        family: families(:empty),
        email: "member-no-ai@example.com",
        password: "Password1!",
        password_confirmation: "Password1!",
        role: :member
      )
      assert user.save, user.errors.full_messages.to_sentence
      assert_not user.show_ai_sidebar?
    end
  ensure
    Setting.openai_access_token = previous
  end

  test "new admin defaults show_ai_sidebar to true even when AI is not available" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    previous = Setting.openai_access_token
    with_env_overrides OPENAI_ACCESS_TOKEN: nil, EXTERNAL_ASSISTANT_URL: nil, EXTERNAL_ASSISTANT_TOKEN: nil, EXTERNAL_ASSISTANT_MODEL: nil do
      Setting.openai_access_token = nil
      user = User.new(
        family: families(:empty),
        email: "admin-no-ai@example.com",
        password: "Password1!",
        password_confirmation: "Password1!",
        role: :admin
      )
      assert user.save, user.errors.full_messages.to_sentence
      assert user.show_ai_sidebar?
    end
  ensure
    Setting.openai_access_token = previous
  end

  test "new member defaults show_ai_sidebar to true when AI is available" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(false)
    user = User.new(
      family: families(:empty),
      email: "member-with-ai@example.com",
      password: "Password1!",
      password_confirmation: "Password1!",
      role: :member
    )
    assert user.save, user.errors.full_messages.to_sentence
    assert user.show_ai_sidebar?
  end

  test "new guest defaults show_ai_sidebar to false when AI is not available" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(true)
    previous = Setting.openai_access_token
    with_env_overrides OPENAI_ACCESS_TOKEN: nil, EXTERNAL_ASSISTANT_URL: nil, EXTERNAL_ASSISTANT_TOKEN: nil, EXTERNAL_ASSISTANT_MODEL: nil do
      Setting.openai_access_token = nil
      user = User.new(
        family: families(:empty),
        email: "guest-no-ai@example.com",
        password: "Password1!",
        password_confirmation: "Password1!",
        role: :guest
      )
      assert user.save, user.errors.full_messages.to_sentence
      assert_not user.show_ai_sidebar?
    end
  ensure
    Setting.openai_access_token = previous
  end

  test "new guest defaults show_ai_sidebar to false when AI is available" do
    Rails.application.config.app_mode.stubs(:self_hosted?).returns(false)
    user = User.new(
      family: families(:empty),
      email: "guest-with-ai@example.com",
      password: "Password1!",
      password_confirmation: "Password1!",
      role: :guest
    )
    assert user.save, user.errors.full_messages.to_sentence
    assert_not user.show_ai_sidebar?
  end

  test "update_dashboard_preferences handles concurrent updates atomically" do
    @user.update!(preferences: {})

    # Simulate concurrent updates from multiple requests
    # Each thread collapses a different section simultaneously
    threads = []
    sections = %w[net_worth_chart outflows_donut cashflow_sankey balance_sheet]

    sections.each_with_index do |section, index|
      threads << Thread.new do
        # Small staggered delays to increase chance of race conditions
        sleep(index * 0.01)

        # Each thread loads its own instance and updates
        user = User.find(@user.id)
        user.update_dashboard_preferences({
          "collapsed_sections" => { section => true }
        })
      end
    end

    # Wait for all threads to complete
    threads.each(&:join)

    # Verify all updates persisted (no data loss from race conditions)
    @user.reload
    sections.each do |section|
      assert @user.dashboard_section_collapsed?(section),
        "Expected #{section} to be collapsed, but it was not. " \
        "Preferences: #{@user.preferences.inspect}"
    end

    # Verify all sections are in the preferences hash
    assert_equal sections.sort,
      @user.preferences.dig("collapsed_sections")&.keys&.sort,
      "Expected all sections to be in preferences"
  end

  test "update_dashboard_preferences merges nested hashes correctly" do
    @user.update!(preferences: {})

    # First update: collapse net_worth
    @user.update_dashboard_preferences({
      "collapsed_sections" => { "net_worth_chart" => true }
    })
    @user.reload

    assert @user.dashboard_section_collapsed?("net_worth_chart")
    assert_not @user.dashboard_section_collapsed?("outflows_donut")

    # Second update: collapse outflows (should preserve net_worth)
    @user.update_dashboard_preferences({
      "collapsed_sections" => { "outflows_donut" => true }
    })
    @user.reload

    assert @user.dashboard_section_collapsed?("net_worth_chart"),
      "First collapsed section should still be collapsed"
    assert @user.dashboard_section_collapsed?("outflows_donut"),
      "Second collapsed section should be collapsed"
  end

  test "update_dashboard_preferences handles section_order updates" do
    @user.update!(preferences: {})

    # Set initial order
    new_order = %w[outflows_donut net_worth_chart cashflow_sankey balance_sheet]
    @user.update_dashboard_preferences({ "section_order" => new_order })
    @user.reload

    assert_equal new_order, @user.dashboard_section_order
  end

  test "update_dashboard_section_hidden hides and re-adds a section without touching other preferences" do
    @user.update!(preferences: { "section_order" => %w[balance_sheet net_worth_chart] })
    assert_equal [], @user.dashboard_hidden_sections

    @user.update_dashboard_section_hidden("net_worth_chart", true)
    @user.update_dashboard_section_hidden("net_worth_chart", true)
    @user.update_dashboard_section_hidden("balance_sheet", true)
    assert_equal %w[net_worth_chart balance_sheet], @user.reload.dashboard_hidden_sections

    @user.update_dashboard_section_hidden("net_worth_chart", false)
    assert_equal %w[balance_sheet], @user.reload.dashboard_hidden_sections
    assert_equal %w[balance_sheet net_worth_chart], @user.dashboard_section_order
  end

  test "update_dashboard_preferences keeps a hidden section's place when the rest are reordered" do
    @user.update!(preferences: {
      "section_order" => %w[cashflow_sankey net_worth_chart balance_sheet outflows_donut],
      "hidden_sections" => %w[net_worth_chart]
    })

    @user.update_dashboard_preferences({ "section_order" => %w[outflows_donut cashflow_sankey balance_sheet] })

    assert_equal %w[outflows_donut cashflow_sankey net_worth_chart balance_sheet], @user.reload.dashboard_section_order
  end

  test "dashboard_section_height returns stored preset or nil" do
    @user.update!(preferences: {})
    assert_nil @user.dashboard_section_height("net_worth_chart")

    @user.update_dashboard_preferences({
      "dashboard_section_layout" => { "net_worth_chart" => { "height" => "tall" } }
    })
    @user.reload

    assert_equal "tall", @user.dashboard_section_height("net_worth_chart")
    assert_nil @user.dashboard_section_height("balance_sheet")
  end

  test "dashboard_section_width returns stored col_span or nil" do
    @user.update!(preferences: {})
    assert_nil @user.dashboard_section_width("cashflow_sankey")

    @user.update_dashboard_preferences({
      "dashboard_section_layout" => { "cashflow_sankey" => { "col_span" => "single" } }
    })

    assert_equal "single", @user.reload.dashboard_section_width("cashflow_sankey")
  end

  test "dashboard_section_layout merges width and height without clobbering" do
    @user.update!(preferences: {})

    @user.update_dashboard_preferences({
      "dashboard_section_layout" => { "net_worth_chart" => { "height" => "tall" } }
    })
    @user.update_dashboard_preferences({
      "dashboard_section_layout" => { "net_worth_chart" => { "col_span" => "full" } }
    })
    @user.reload

    assert_equal "tall", @user.dashboard_section_height("net_worth_chart")
    assert_equal "full", @user.dashboard_section_width("net_worth_chart")
  end

  test "handles empty preferences gracefully for dashboard methods" do
    @user.update!(preferences: {})

    # dashboard_section_collapsed? should return false when key is missing
    assert_not @user.dashboard_section_collapsed?("net_worth_chart"),
      "Should return false when collapsed_sections key is missing"

    # dashboard_section_order should return default order when key is missing
    assert_equal %w[insights_feed cashflow_sankey outflows_donut net_worth_chart balance_sheet],
      @user.dashboard_section_order,
      "Should return default order when section_order key is missing"

    # update_dashboard_preferences should work with empty preferences
    @user.update_dashboard_preferences({ "section_order" => %w[balance_sheet] })
    @user.reload

    assert_equal %w[balance_sheet], @user.preferences["section_order"]
  end

  test "handles empty preferences gracefully for reports methods" do
    @user.update!(preferences: {})

    # reports_section_collapsed? should return false when key is missing
    assert_not @user.reports_section_collapsed?("trends_insights"),
      "Should return false when reports_collapsed_sections key is missing"

    # reports_section_order should return default order when key is missing
    assert_equal %w[trends_insights transactions_breakdown],
      @user.reports_section_order,
      "Should return default order when reports_section_order key is missing"

    # update_reports_preferences should work with empty preferences
    @user.update_reports_preferences({ "reports_section_order" => %w[transactions_breakdown] })
    @user.reload

    assert_equal %w[transactions_breakdown], @user.preferences["reports_section_order"]
  end

  test "Reports reads the order and collapsed set already stored under its original keys" do
    # Written straight to the column, as preferences saved before the
    # namespaced readers existed were.
    @user.update_columns(preferences: {
      "reports_section_order" => %w[transactions_breakdown net_worth trends_insights],
      "reports_collapsed_sections" => { "net_worth" => true, "trends_insights" => false }
    })
    @user.reload

    assert_equal %w[transactions_breakdown net_worth trends_insights], @user.reports_section_order
    assert_equal @user.reports_section_order, @user.section_order("reports")
    assert @user.reports_section_collapsed?("net_worth")
    assert @user.section_collapsed?("reports", "net_worth")
    assert_not @user.reports_section_collapsed?("trends_insights")
    assert_not @user.reports_section_collapsed?("transactions_breakdown")
  end

  test "update_reports_preferences keeps writing the original keys and merges each toggle" do
    @user.update!(preferences: { "reports_section_order" => %w[net_worth], "reports_collapsed_sections" => { "net_worth" => true } })

    @user.update_reports_preferences({ "reports_collapsed_sections" => { "trends_insights" => true } })
    @user.reload

    assert_equal %w[net_worth], @user.preferences["reports_section_order"], "a toggle must not write an order"
    assert_equal({ "net_worth" => true, "trends_insights" => true }, @user.preferences["reports_collapsed_sections"])

    @user.update_reports_preferences({ "reports_section_order" => %w[trends_insights net_worth] })
    @user.reload

    assert_equal %w[trends_insights net_worth], @user.preferences["reports_section_order"]
    assert_equal({ "net_worth" => true, "trends_insights" => true }, @user.preferences["reports_collapsed_sections"])
    assert_equal %w[reports_collapsed_sections reports_section_order], @user.preferences.keys.sort
  end

  test "section preferences are namespaced so two pages never touch each other's keys" do
    @user.update!(preferences: {})

    @user.update_section_preferences("reports", order: %w[transactions_breakdown], collapsed: { "trends_insights" => true })
    @user.update_section_preferences("portfolio", order: %w[accounts], collapsed: { "accounts" => true })
    @user.reload

    assert_equal %w[transactions_breakdown], @user.section_order("reports")
    assert_equal %w[accounts], @user.section_order("portfolio")
    assert @user.section_collapsed?("reports", "trends_insights")
    assert_not @user.section_collapsed?("reports", "accounts")
    assert @user.section_collapsed?("portfolio", "accounts")
    assert_not @user.section_collapsed?("portfolio", "trends_insights")

    assert_equal %w[transactions_breakdown], @user.reports_section_order
    assert @user.reports_section_collapsed?("trends_insights")
    assert_equal %w[reports_section_order reports_collapsed_sections portfolio_section_order portfolio_collapsed_sections].sort,
      @user.preferences.keys.sort
  end

  test "the portfolio order defaults to the registry's keys and collapsing writes no order" do
    @user.update!(preferences: {})

    assert_equal Portfolio::SectionRegistry::KEYS, @user.section_order("portfolio")
    assert_not @user.section_collapsed?("portfolio", "accounts")

    @user.update_section_preferences("portfolio", collapsed: { "accounts" => true })
    @user.reload

    assert @user.section_collapsed?("portfolio", "accounts")
    assert_nil @user.preferences["portfolio_section_order"], "collapsing must not write an order"
    assert_equal Portfolio::SectionRegistry::KEYS, @user.section_order("portfolio")
  end

  test "section preferences reject an unknown namespace" do
    assert_raises(ArgumentError) { @user.section_order("dashboard") }
    assert_raises(ArgumentError) { @user.section_collapsed?("dashboard", "net_worth") }
    assert_raises(ArgumentError) { @user.update_section_preferences("settings", order: []) }
  end

  # Safe navigation skips its arguments when the receiver is nil, so the
  # namespace check has to run before preferences is read.
  test "section preferences reject an unknown namespace when preferences is nil" do
    @user.preferences = nil

    assert_raises(ArgumentError) { @user.section_order("dashboard") }
    assert_raises(ArgumentError) { @user.section_collapsed?("dashboard", "net_worth") }
    assert_not @user.section_collapsed?("reports", "net_worth")
  end

  # Both pages' endpoints write through this method, so the shapes the readers
  # rely on (an array of keys, a hash of key => flag) are enforced here.
  test "section preferences store only an array of keys and a hash of flags" do
    @user.update!(preferences: { "reports_section_order" => %w[net_worth], "reports_collapsed_sections" => { "net_worth" => true } })

    @user.update_section_preferences("reports", order: "net_worth", collapsed: "net_worth")
    @user.reload

    assert_equal %w[net_worth], @user.preferences["reports_section_order"], "a scalar order must not replace the stored one"
    assert_equal({ "net_worth" => true }, @user.preferences["reports_collapsed_sections"], "a scalar collapsed set must not be stored")

    @user.update_section_preferences("reports", order: [ "trends_insights", :net_worth, "trends_insights" ],
                                                collapsed: { "trends_insights" => "true", net_worth: "0" })
    @user.reload

    assert_equal %w[trends_insights net_worth], @user.preferences["reports_section_order"]
    assert_equal({ "net_worth" => false, "trends_insights" => true }, @user.preferences["reports_collapsed_sections"])
  end

  test "a stored section order that repeats a key reads each key once" do
    @user.update_columns(preferences: { "reports_section_order" => %w[net_worth trends_insights net_worth] })

    assert_equal %w[net_worth trends_insights], @user.section_order("reports")
  end

  test "a stored section order that is not an array reads as the default" do
    @user.update_columns(preferences: { "reports_section_order" => "net_worth", "portfolio_section_order" => { "a" => 1 } })

    assert_equal %w[trends_insights transactions_breakdown], @user.section_order("reports")
    assert_equal Portfolio::SectionRegistry::KEYS, @user.section_order("portfolio")
  end

  test "a stored collapsed set that is not a hash reads as nothing collapsed and is replaced by a toggle" do
    @user.update_columns(preferences: { "reports_collapsed_sections" => "net_worth" })

    assert_not @user.section_collapsed?("reports", "net_worth")

    @user.update_section_preferences("reports", collapsed: { "net_worth" => true })

    assert_equal({ "net_worth" => true }, @user.reload.preferences["reports_collapsed_sections"])
  end

  test "handles missing nested keys in preferences for collapsed sections" do
    @user.update!(preferences: { "section_order" => %w[cashflow] })

    # Should return false when collapsed_sections key is missing entirely
    assert_not @user.dashboard_section_collapsed?("net_worth_chart"),
      "Should return false when collapsed_sections key is missing"

    # Should return false when section_key is missing from collapsed_sections
    @user.update!(preferences: { "collapsed_sections" => {} })
    assert_not @user.dashboard_section_collapsed?("net_worth_chart"),
      "Should return false when section key is missing from collapsed_sections"
  end

  # Default account for transactions
  test "default_account_for_transactions returns account when active and manual" do
    account = accounts(:depository)
    @user.update!(default_account: account)
    assert_equal account, @user.default_account_for_transactions
  end

  test "default_account_for_transactions returns nil when account is disabled" do
    account = accounts(:depository)
    @user.update!(default_account: account)
    account.disable!
    assert_nil @user.default_account_for_transactions
  end

  test "default_account_for_transactions returns nil when account is linked" do
    account = accounts(:depository)
    @user.update!(default_account: account)
    plaid_account = plaid_accounts(:one)
    AccountProvider.create!(account: account, provider: plaid_account)
    account.reload
    assert_nil @user.default_account_for_transactions
  end

  test "default_account_for_transactions returns nil when no default set" do
    assert_nil @user.default_account_for_transactions
  end

  test "transfer_to_family! clears a shared default account" do
    user = users(:family_member)
    user.update!(role: "admin", default_account: accounts(:depository))

    new_family = Family.create!(name: "Transferred Family")

    user.transfer_to_family!(new_family, role: "admin")

    user.reload

    assert_equal new_family, user.family
    assert_nil user.default_account_id
    assert_nil user.default_account_for_transactions
  end

  test "transfer_to_family! moves owned account provider items and statements" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Transferred Provider Family")
    account = Account.create!(family: source_family, owner: user, name: "Synced Checking", balance: 100, currency: "USD", accountable: Depository.new)
    plaid_item = PlaidItem.create!(family: source_family, plaid_id: "item_transfer_#{SecureRandom.hex(4)}", access_token: "token", name: "Transfer Bank")
    plaid_account = PlaidAccount.create!(plaid_item: plaid_item, plaid_id: "acct_transfer_#{SecureRandom.hex(4)}", name: "Transfer Checking", plaid_type: "depository", currency: "USD", current_balance: 100)
    AccountProvider.create!(account: account, provider: plaid_account)
    statement = AccountStatement.create_from_upload!(
      family: source_family,
      account: account,
      file: uploaded_file(filename: "transfer-statement.csv", content_type: "text/csv", content: "date,amount\n2026-01-01,10\n")
    )

    user.transfer_to_family!(new_family, role: "admin")

    assert_equal new_family, user.reload.family
    assert_equal new_family, account.reload.family
    assert_equal new_family, plaid_item.reload.family
    assert_equal new_family, statement.reload.family

    # The connection's owner has to follow it across, or it would be left
    # pointing at a user in the family it just left.
    assert_equal user, plaid_item.owner
  end

  test "transfer_to_family! moves unmapped FinanceKit items owned by the user" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Transferred FinanceKit Family")
    user.update!(role: "admin", preferences: user.preferences.merge("preview_features_enabled" => true))
    financekit_item = Financekit::Enrollment.create!(user, {
      "enrollment_id" => SecureRandom.uuid,
      "protocol_version" => Financekit::VERSION,
      "consent" => {
        "version" => 1,
        "granted_at" => Time.current.iso8601,
        "selected_source_account_ids" => [ SecureRandom.uuid ],
        "upload_authorized" => true,
        "family_visibility_acknowledged" => true,
        "remote_processing_acknowledged" => true
      }
    }).item

    user.transfer_to_family!(new_family, role: "admin")

    assert_equal new_family, user.reload.family
    assert_equal new_family, financekit_item.reload.family
    assert financekit_item.pending_account_setup?
    assert_not_equal source_family, financekit_item.family
  end

  test "transfer_to_family! rejects FinanceKit lineages mapped by another user" do
    user = users(:family_member)
    other_user = users(:family_admin)
    source_family = user.family
    new_family = Family.create!(name: "Rejected FinanceKit Family")
    moved_account = Account.create!(family: source_family, owner: user, name: "Shared FinanceKit Checking",
      balance: 100, currency: "USD", accountable: Depository.new(subtype: "checking"))
    AccountShare.create!(account: moved_account, user: other_user, permission: "full_control")
    other_user.update!(preferences: other_user.preferences.merge("preview_features_enabled" => true))
    source_id = SecureRandom.uuid
    financekit_item = Financekit::Enrollment.create!(other_user, {
      "enrollment_id" => SecureRandom.uuid,
      "protocol_version" => Financekit::VERSION,
      "consent" => {
        "version" => 1,
        "granted_at" => Time.current.iso8601,
        "selected_source_account_ids" => [ source_id ],
        "upload_authorized" => true,
        "family_visibility_acknowledged" => true,
        "remote_processing_acknowledged" => true
      }
    }).item
    FinancekitAccount.map!(financekit_item, source_id, {
      "expected_version" => 0,
      "action" => "link",
      "account_id" => moved_account.id,
      "name" => "Shared FinanceKit Checking",
      "institution_name" => "Apple Wallet",
      "currency" => "USD",
      "accountable_type" => "Depository",
      "subtype" => "checking",
      "ledger_timezone" => "America/New_York"
    })
    financekit_item.activate!

    error = assert_raises(ActiveRecord::RecordInvalid) do
      user.transfer_to_family!(new_family, role: "admin")
    end

    assert_includes error.record.errors[:base], I18n.t("activerecord.errors.models.user.attributes.base.provider_item_has_other_accounts")
    assert_equal source_family, user.reload.family
    assert_equal source_family, moved_account.reload.family
    assert_equal source_family, financekit_item.reload.family
    assert_equal source_family, financekit_item.financekit_account_lineages.sole.reload.family
  end

  test "transfer_to_family! rejects provider items linked to accounts outside the transfer" do
    user = users(:family_member)
    other_user = users(:family_admin)
    source_family = user.family
    new_family = Family.create!(name: "Rejected Provider Family")
    moved_account = Account.create!(family: source_family, owner: user, name: "Moved Synced", balance: 100, currency: "USD", accountable: Depository.new)
    remaining_account = Account.create!(family: source_family, owner: other_user, name: "Remaining Synced", balance: 200, currency: "USD", accountable: Depository.new)
    plaid_item = PlaidItem.create!(family: source_family, plaid_id: "item_reject_#{SecureRandom.hex(4)}", access_token: "token", name: "Shared Bank")
    moved_plaid_account = PlaidAccount.create!(plaid_item: plaid_item, plaid_id: "acct_reject_moved_#{SecureRandom.hex(4)}", name: "Moved Checking", plaid_type: "depository", currency: "USD", current_balance: 100)
    remaining_plaid_account = PlaidAccount.create!(plaid_item: plaid_item, plaid_id: "acct_reject_remaining_#{SecureRandom.hex(4)}", name: "Remaining Checking", plaid_type: "depository", currency: "USD", current_balance: 200)
    AccountProvider.create!(account: moved_account, provider: moved_plaid_account)
    AccountProvider.create!(account: remaining_account, provider: remaining_plaid_account)

    error = assert_raises(ActiveRecord::RecordInvalid) do
      user.transfer_to_family!(new_family, role: "admin")
    end

    assert_includes error.record.errors[:base], I18n.t("activerecord.errors.models.user.attributes.base.provider_item_has_other_accounts")
    assert_equal source_family, user.reload.family
    assert_equal source_family, moved_account.reload.family
    assert_equal source_family, plaid_item.reload.family
  end

  test "transfer_to_family! moves the user's Plaid keys with the connections linked on them" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Transferred Keys Family")
    plaid_credential = transfer_plaid_credential(owner: user)
    unused_credential = transfer_plaid_credential(owner: user)
    plaid_item = transfer_plaid_item(owner: user, plaid_credential: plaid_credential)

    user.transfer_to_family!(new_family, role: "admin")

    assert_equal new_family, plaid_item.reload.family
    assert_equal new_family, plaid_credential.reload.family
    assert_equal new_family, unused_credential.reload.family
    assert_equal plaid_credential, plaid_item.plaid_credential
    assert_equal user, plaid_credential.owner
    assert_not_equal source_family, plaid_credential.family
  end

  test "transfer_to_family! rejects Plaid keys that connections staying behind use" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Rejected Keys Family")
    plaid_credential = transfer_plaid_credential(owner: user)
    staying_item = transfer_plaid_item(owner: users(:family_admin), plaid_credential: plaid_credential)

    error = assert_raises(ActiveRecord::RecordInvalid) do
      user.transfer_to_family!(new_family, role: "admin")
    end

    assert_includes error.record.errors[:base], I18n.t("activerecord.errors.models.user.attributes.base.plaid_credential_has_other_items")
    assert_equal source_family, user.reload.family
    assert_equal source_family, plaid_credential.reload.family
    assert_equal source_family, staying_item.reload.family
  end

  # Family#create_plaid_item! saves an item with a set under the set's row
  # lock, so the transfer waits for it and then sees the item. Both take the
  # user's row before the set's, so neither can hold one while waiting for
  # the other.
  test "transfer_to_family! locks the user, then the user's Plaid keys before checking their connections" do
    user = users(:family_member)
    transfer_plaid_credential(owner: user)
    new_family = Family.create!(name: "Locked Keys Family")

    locks = capture_sql_queries { user.transfer_to_family!(new_family, role: "admin") }.grep(/FOR UPDATE/)

    assert_match(/FROM "users" WHERE "users"."id" = .* FOR UPDATE/, locks.first)
    assert_match(/FROM "plaid_credentials" WHERE "plaid_credentials"."owner_id" = .* FOR UPDATE/, locks.second)
  end

  test "transfer_to_family! rejects a connection linked on someone else's Plaid keys" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Rejected Item Keys Family")
    plaid_credential = transfer_plaid_credential(owner: users(:family_admin))
    plaid_item = transfer_plaid_item(owner: user, plaid_credential: plaid_credential)

    error = assert_raises(ActiveRecord::RecordInvalid) do
      user.transfer_to_family!(new_family, role: "admin")
    end

    assert_includes error.record.errors[:base], I18n.t("activerecord.errors.models.user.attributes.base.plaid_item_uses_other_credential")
    assert_equal source_family, user.reload.family
    assert_equal source_family, plaid_item.reload.family
  end

  # A set loses its owner when that user is deleted. Only the sets a user owns
  # move with them, so a connection on an owner-less set can't move either.
  test "transfer_to_family! rejects a connection linked on Plaid keys that have no owner" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Ownerless Keys Family")
    plaid_credential = transfer_plaid_credential(owner: users(:family_admin))
    plaid_credential.update_column(:owner_id, nil)
    plaid_item = transfer_plaid_item(owner: user, plaid_credential: plaid_credential)

    error = assert_raises(ActiveRecord::RecordInvalid) do
      user.transfer_to_family!(new_family, role: "admin")
    end

    assert_includes error.record.errors[:base], I18n.t("activerecord.errors.models.user.attributes.base.plaid_item_uses_other_credential")
    assert_equal source_family, plaid_credential.reload.family
    assert_equal source_family, plaid_item.reload.family
  end

  # Set names are unique in a family. The refusal names the reason on the user,
  # so Admin::UsersController can show it.
  test "transfer_to_family! refuses Plaid keys whose name the new family already uses" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Clashing Keys Family")
    plaid_credential = transfer_plaid_credential(owner: user)
    plaid_item = transfer_plaid_item(owner: user, plaid_credential: plaid_credential)
    new_family.plaid_credentials.create!(name: plaid_credential.name, environment: "sandbox", client_id: "client-taken", secret: "secret-taken")

    error = assert_raises(ActiveRecord::RecordInvalid) do
      user.transfer_to_family!(new_family, role: "admin")
    end

    assert_equal user, error.record
    assert_includes error.record.errors[:base], I18n.t("activerecord.errors.models.user.attributes.base.plaid_credential_name_taken")
    assert_equal source_family, user.reload.family
    assert_equal source_family, plaid_credential.reload.family
    assert_equal source_family, plaid_item.reload.family
  end

  # SSO-only user security tests
  test "sso_only? returns true for user with OIDC identity and no password" do
    sso_user = users(:sso_only)
    assert_nil sso_user.password_digest
    assert sso_user.oidc_identities.exists?
    assert sso_user.sso_only?
  end

  test "sso_only? returns false for user with password and OIDC identity" do
    # family_admin has both password and OIDC identity
    assert @user.password_digest.present?
    assert @user.oidc_identities.exists?
    assert_not @user.sso_only?
  end

  test "sso_only? returns false for user with password but no OIDC identity" do
    user_without_oidc = users(:empty)
    assert user_without_oidc.password_digest.present?
    assert_not user_without_oidc.oidc_identities.exists?
    assert_not user_without_oidc.sso_only?
  end

  test "has_local_password? returns true when password_digest is present" do
    assert @user.has_local_password?
  end

  test "has_local_password? returns false when password_digest is nil" do
    sso_user = users(:sso_only)
    assert_not sso_user.has_local_password?
  end

  test "user can be created without password when skip_password_validation is true" do
    user = User.new(
      email: "newssuser@example.com",
      first_name: "New",
      last_name: "SSO User",
      skip_password_validation: true,
      family: families(:empty)
    )
    assert user.valid?, user.errors.full_messages.to_sentence
    assert user.save
    assert_nil user.password_digest
  end

  test "user requires password on create when skip_password_validation is false" do
    user = User.new(
      email: "needspassword@example.com",
      first_name: "Needs",
      last_name: "Password",
      family: families(:empty)
    )
    assert_not user.valid?
    assert_includes user.errors[:password], "can't be blank"
  end

  test "only a super admin manages instance settings when the instance hosts several families" do
    assert Family.count > 1

    assert users(:sure_support_staff).manages_instance_settings?
    assert_not users(:family_admin).manages_instance_settings?
    assert_not users(:family_member).manages_instance_settings?

    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    assert_not users(:family_admin).manages_instance_settings?
  end

  test "the admins of the only family on a self-hosted instance manage instance settings" do
    Family.stubs(:count).returns(1)

    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    assert users(:family_admin).manages_instance_settings?
    assert_not users(:family_member).manages_instance_settings?

    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    assert_not users(:family_admin).manages_instance_settings?
  end

  test "generated demo families do not revoke the only real family's instance settings access" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    real_family = families(:dylan_family)
    Family.where.not(id: real_family.id).each do |demo_family|
      demo_family.start_subscription!(Subscription::DEMO_STRIPE_ID)
    end

    assert users(:family_admin).manages_instance_settings?
    assert_not users(:family_member).manages_instance_settings?
    assert_not users(:empty).manages_instance_settings?, "demo admins must not manage instance settings"

    # Even a demo-only installation must not grant its public demo login access.
    Family.stubs(:count).returns(1)
    assert_not users(:empty).manages_instance_settings?
    Family.unstub(:count)

    # An unmarked household still counts, even if it calls itself Demo Family.
    Family.create!(name: "Demo Family")
    assert_not users(:family_admin).manages_instance_settings?
  end

  test "demo exclusion does not grant family admins instance access in managed mode" do
    Family.where.not(id: families(:dylan_family).id).each do |demo_family|
      demo_family.start_subscription!(Subscription::DEMO_STRIPE_ID)
    end
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)

    assert_not users(:family_admin).manages_instance_settings?
    assert users(:sure_support_staff).manages_instance_settings?
  end

  # First user role assignment tests
  test "role_for_new_family_creator returns super_admin when no users exist" do
    # Delete all users to simulate fresh instance
    User.connection.disable_referential_integrity { User.delete_all }

    assert_equal :super_admin, User.role_for_new_family_creator
  end

  test "role_for_new_family_creator returns admin-capable fallback role when users exist" do
    # Users exist from fixtures
    assert User.exists?

    assert_equal :admin, User.role_for_new_family_creator
    assert_equal :admin, User.role_for_new_family_creator(fallback_role: :member)
    assert_equal :admin, User.role_for_new_family_creator(fallback_role: :guest)
    assert_equal :admin, User.role_for_new_family_creator(fallback_role: "custom_role")
    assert_equal "super_admin", User.role_for_new_family_creator(fallback_role: "super_admin")
  end

  test "first user role lock makes concurrent family creators deterministic" do
    created_family_ids = Queue.new

    User.connection.disable_referential_integrity { User.delete_all }
    first_user_saved = Queue.new
    creator_errors = Queue.new

    first_creator = Thread.new do
      signaled = false

      ActiveRecord::Base.connection_pool.with_connection do
        ActiveRecord::Base.transaction do
          family = Family.create!
          created_family_ids << family.id

          User.lock_first_user_role!
          user = User.create!(
            email: "concurrent-first@example.com",
            password: user_password_test,
            family: family,
            role: User.role_for_new_family_creator
          )
          first_user_saved << user.id
          signaled = true
          sleep 0.1
        end
      end
    rescue StandardError => e
      creator_errors << e
      first_user_saved << nil unless signaled
    end

    first_user_saved.pop
    second_creator = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActiveRecord::Base.transaction do
          family = Family.create!
          created_family_ids << family.id

          User.lock_first_user_role!
          User.create!(
            email: "concurrent-second@example.com",
            password: user_password_test,
            family: family,
            role: User.role_for_new_family_creator
          )
        end
      end
    rescue StandardError => e
      creator_errors << e
    end

    [ first_creator, second_creator ].each(&:join)
    raise creator_errors.pop(true) unless creator_errors.empty?

    assert_equal 1, User.where(role: :super_admin).count
    assert User.find_by(email: "concurrent-first@example.com").super_admin?
    assert User.find_by(email: "concurrent-second@example.com").admin?
  ensure
    [ first_creator, second_creator ].compact.each(&:join)

    family_ids = []
    family_ids << created_family_ids.pop(true) until created_family_ids.empty?

    User.connection.disable_referential_integrity do
      User.where(email: %w[concurrent-first@example.com concurrent-second@example.com]).delete_all
      Family.where(id: family_ids).delete_all if family_ids.any?
    end
  end

  # Preview features preference tests
  test "preview_features_enabled? defaults to false" do
    @user.update!(preferences: {})
    assert_not @user.preview_features_enabled?
  end

  test "preview_features_enabled? true only when explicitly true" do
    @user.update!(preferences: { "preview_features_enabled" => true })
    assert @user.preview_features_enabled?

    @user.update!(preferences: { "preview_features_enabled" => false })
    assert_not @user.preview_features_enabled?

    @user.update!(preferences: { "preview_features_enabled" => "yes" })
    assert_not @user.preview_features_enabled?, "truthy non-boolean should not enable"
  end

  # ActiveStorage attachment cleanup tests
  test "purging a user removes attached profile image" do
    user = users(:family_admin)
    user.profile_image.attach(
      io: StringIO.new("profile-image-data"),
      filename: "profile.png",
      content_type: "image/png"
    )

    attachment_id = user.profile_image.id
    assert ActiveStorage::Attachment.exists?(attachment_id)

    perform_enqueued_jobs do
      user.purge
    end

    assert_not User.exists?(user.id)
    assert_not ActiveStorage::Attachment.exists?(attachment_id)
  end

  # Admin-initiated permanent removal (super-admin action)
  test "permanently_remove! deactivates, revokes all credentials, and schedules purge" do
    target = users(:family_member)
    target.sessions.create!
    assert target.sessions.exists?
    assert target.api_keys.exists?
    assert target.oidc_identities.exists?

    assert target.permanently_remove!

    target.reload
    assert_not target.active?
    assert_empty target.sessions
    assert_empty target.api_keys
    assert_empty target.oidc_identities
  end

  test "permanently_remove! is blocked (fail-closed) for an admin with co-members and keeps credentials" do
    target = users(:family_admin)
    target.sessions.create!
    assert_operator target.family.users.count, :>, 1

    assert_not target.permanently_remove!

    assert target.reload.active?
    assert target.sessions.exists?
    assert target.oidc_identities.exists?
  end

  test "permanently_remove! schedules purge for an already inactive user" do
    target = users(:family_member)
    target.update_column(:active, false)

    assert_enqueued_with(job: UserPurgeJob, args: [ target ]) do
      assert target.permanently_remove!
    end
  end

  test "purging an impersonated user nullifies the admin's active_impersonator_session instead of failing" do
    admin = users(:sure_support_staff)
    target = users(:family_member)
    impersonation = ImpersonationSession.create!(impersonator: admin, impersonated: target, status: :in_progress)
    admin_session = admin.sessions.create!(active_impersonator_session: impersonation)

    # UserPurgeJob may run before the admin's next request notices the
    # target is gone — dependent: :destroy on User#impersonated_support_sessions
    # destroys the ImpersonationSession row underneath the admin's still-live
    # Session. Without ON DELETE SET NULL on that FK, this raises
    # ActiveRecord::InvalidForeignKey instead of completing the purge.
    perform_enqueued_jobs do
      target.purge
    end

    assert_not User.exists?(target.id)
    assert_nil admin_session.reload.active_impersonator_session_id
  end

  test "with_active_lock! rejects an inactive user without yielding" do
    @user.update_column(:active, false)
    yielded = false

    assert_raises(User::InactiveError) do
      @user.with_active_lock! { yielded = true }
    end

    assert_not yielded
  end

  test "with_active_lock! translates RecordNotFound only when the lock itself can't find the row" do
    @user.stubs(:with_lock).raises(ActiveRecord::RecordNotFound)

    assert_raises(User::InactiveError) do
      @user.with_active_lock! { flunk "should not yield when the row can't be locked" }
    end
  end

  test "with_active_lock! does not misreport a RecordNotFound raised inside the yielded block" do
    # A failure unrelated to the user's own activity status (e.g. resolving
    # some other record inside the caller's block) must propagate as-is,
    # not get swallowed into "this user is inactive".
    assert_raises(ActiveRecord::RecordNotFound) do
      @user.with_active_lock! { raise ActiveRecord::RecordNotFound, "unrelated record missing" }
    end
  end

  test "deactivate refuses the last active super admin" do
    family = Family.create!(name: "Sole admin family", locale: "en", date_format: "%m-%d-%Y", currency: "USD")
    target = User.create!(
      family: family,
      email: "sole-super-admin@example.com",
      password: user_password_test,
      role: :super_admin
    )
    User.where(role: :super_admin).where.not(id: target.id).update_all(active: false)

    assert_not target.deactivate
    assert target.reload.active?
    assert_match(/last active super admin/, target.errors.full_messages.to_sentence)
  end

  test "purging the last user cascades to remove family and its export attachments" do
    family = Family.create!(name: "Solo Family", locale: "en", date_format: "%m-%d-%Y", currency: "USD")
    user = User.create!(family: family, email: "solo@example.com", password: "Password123!")
    export = family.family_exports.create!
    export.export_file.attach(
      io: StringIO.new("export-data"),
      filename: "export.zip",
      content_type: "application/zip"
    )

    export_attachment_id = export.export_file.id
    assert ActiveStorage::Attachment.exists?(export_attachment_id)

    perform_enqueued_jobs do
      user.purge
    end

    assert_not Family.exists?(family.id)
    assert_not ActiveStorage::Attachment.exists?(export_attachment_id)
  end

  test "cannot demote the last super admin in the system" do
    User.where(role: :super_admin).update_all(role: :member)
    solo_super_admin = users(:sure_support_staff)
    solo_super_admin.update!(role: :super_admin)

    solo_super_admin.role = :member
    assert_not solo_super_admin.valid?
    assert_includes solo_super_admin.errors[:role], "Cannot demote the last super admin in the system."
  end

  test "can demote super admin if another super admin exists" do
    admin1 = users(:family_admin)
    admin1.update!(role: :super_admin)

    admin2 = users(:sure_support_staff)
    admin2.update!(role: :super_admin)

    assert admin1.update(role: :member)
  end

  test "deactivating a user revokes their API keys, access tokens, and authorization grants" do
    user = users(:family_member)
    api_key = ApiKey.create!( # pipelock:ignore
      user: user,
      name: "Test Key",
      display_key: "test_revoke_key_#{SecureRandom.hex(8)}",
      scopes: [ "read" ]
    )
    app = Doorkeeper::Application.create!(
      name: "Test App #{SecureRandom.hex(4)}",
      redirect_uri: "https://example.com/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: user.id,
      scopes: "read_write",
      expires_in: 1.year
    )
    # An unexchanged authorization code — the step before a token is minted,
    # which /oauth/token would otherwise still accept post-deactivation.
    grant = Doorkeeper::AccessGrant.create!(
      application: app,
      resource_owner_id: user.id,
      redirect_uri: app.redirect_uri,
      expires_in: 10.minutes,
      scopes: "read_write"
    )

    assert api_key.active?
    assert_nil token.revoked_at
    assert_nil grant.revoked_at

    user.deactivate

    assert api_key.reload.revoked?
    assert token.reload.revoked_at.present?
    assert grant.reload.revoked_at.present?
  end
  test "password_challenge must match the current password when given" do
    @user.assign_attributes(password_challenge: "wrongpassword123", password: "NewPassword123!")
    assert_not @user.valid?
    assert @user.errors.of_kind?(:password_challenge, :invalid)

    @user.assign_attributes(password_challenge: "", password: "NewPassword123!")
    assert_not @user.valid?

    @user.assign_attributes(password_challenge: user_password_test, password: "NewPassword123!")
    assert @user.valid?
  end

  test "password_challenge is not checked when not given" do
    @user.password = "NewPassword123!"
    assert @user.valid?
  end

  test "password_confirmation must match when given" do
    @user.assign_attributes(password: "NewPassword123!", password_confirmation: "OtherPassword123!")
    assert_not @user.valid?
    assert @user.errors.of_kind?(:password_confirmation, :confirmation)

    @user.password_confirmation = "NewPassword123!"
    assert @user.valid?
  end

  test "changing the password revokes OAuth access tokens and grants but keeps API keys" do
    user = users(:family_member)
    api_key = ApiKey.create!( # pipelock:ignore
      user: user,
      name: "Test Key",
      display_key: "test_password_key_#{SecureRandom.hex(8)}",
      scopes: [ "read" ]
    )
    app = Doorkeeper::Application.create!(
      name: "Test App #{SecureRandom.hex(4)}",
      redirect_uri: "https://example.com/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: user.id,
      scopes: "read_write",
      expires_in: 1.year,
      use_refresh_token: true
    )
    grant = Doorkeeper::AccessGrant.create!(
      application: app,
      resource_owner_id: user.id,
      redirect_uri: app.redirect_uri,
      expires_in: 10.minutes,
      scopes: "read_write"
    )
    other_token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: users(:family_admin).id,
      scopes: "read_write",
      expires_in: 1.year
    )

    user.update!(password: "NewSecure1!pass", password_confirmation: "NewSecure1!pass")

    assert token.reload.revoked_at.present?
    assert grant.reload.revoked_at.present?
    assert api_key.reload.active?
    assert_nil other_token.reload.revoked_at
  end

  test "updating a user without changing the password keeps OAuth access tokens" do
    user = users(:family_member)
    app = Doorkeeper::Application.create!(
      name: "Test App #{SecureRandom.hex(4)}",
      redirect_uri: "https://example.com/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: user.id,
      scopes: "read_write",
      expires_in: 1.year
    )

    user.update!(first_name: "Renamed")

    assert_nil token.reload.revoked_at
  end

  test "changing the password revokes a token minted before the change commits" do
    user = users(:family_member)
    app = Doorkeeper::Application.create!(
      name: "Test App #{SecureRandom.hex(4)}",
      redirect_uri: "https://example.com/callback",
      confidential: false
    )
    late_token = nil

    User.transaction do
      user.update!(password: "NewSecure1!pass", password_confirmation: "NewSecure1!pass")
      # Stands in for a token issued without the user lock after the
      # in-transaction sweep has run.
      late_token = Doorkeeper::AccessToken.create!( # pipelock:ignore
        application: app,
        resource_owner_id: user.id,
        scopes: "read_write",
        expires_in: 1.year,
        use_refresh_token: true
      )
    end

    assert late_token.reload.revoked_at.present?
  end

  test "with_active_lock! rejects a password fingerprint taken before a password change" do
    user = users(:family_member)
    fingerprint = user.password_fingerprint

    assert_equal :ok, user.with_active_lock!(password_fingerprint: fingerprint) { :ok }

    User.find(user.id).update!(password: "NewSecure1!pass", password_confirmation: "NewSecure1!pass")

    assert_raises(User::StaleCredentialsError) do
      user.with_active_lock!(password_fingerprint: fingerprint) { flunk "must not run" }
    end
  end

  test "update_manual_account_order keeps other groups and only accessible accounts" do
    @user.update_manual_account_order("credit_card", [ accounts(:credit_card).id ])
    foreign = families(:empty).accounts.create!(name: "Foreign", currency: "USD", balance: 0, accountable: Depository.new, owner: users(:empty))

    assert @user.update_manual_account_order("depository", [ accounts(:connected).id, foreign.id, accounts(:depository).id, "not-a-uuid" ])

    order = @user.reload.manual_account_order
    assert_equal [ accounts(:connected).id, accounts(:depository).id ], order["depository"]
    assert_equal [ accounts(:credit_card).id ], order["credit_card"]
  end

  test "update_manual_account_order drops family accounts not shared with the user" do
    unshared = families(:dylan_family).accounts.create!(name: "Unshared", currency: "USD", balance: 0, accountable: Depository.new, owner: users(:family_member))

    assert @user.update_manual_account_order("depository", [ unshared.id, accounts(:depository).id ])

    assert_equal [ accounts(:depository).id ], @user.reload.manual_account_order["depository"]
  end

  test "update_manual_account_order drops accounts from another group" do
    @user.update_manual_account_order("depository", [ accounts(:credit_card).id, accounts(:depository).id ])

    assert_equal [ accounts(:depository).id ], @user.reload.manual_account_order["depository"]
  end

  test "update_manual_account_order rejects account ids that are not a list" do
    assert_not @user.update_manual_account_order("depository", { "0" => accounts(:depository).id })
    assert_equal({}, @user.reload.manual_account_order)
  end

  test "update_manual_account_order rejects unknown groups" do
    assert_not @user.update_manual_account_order("transactions", [ accounts(:depository).id ])
    assert_equal({}, @user.reload.manual_account_order)
  end

  test "reports biggest expenses limit defaults to 10 and only returns an offered choice" do
    @user.update_columns(preferences: {})
    assert_equal 10, @user.reports_biggest_expenses_limit

    @user.update_columns(preferences: { "reports_biggest_expenses_limit" => 25 })
    assert_equal 25, @user.reload.reports_biggest_expenses_limit

    @user.update_columns(preferences: { "reports_biggest_expenses_limit" => 7 })
    assert_equal 10, @user.reload.reports_biggest_expenses_limit
  end

  test "update_reports_preferences stores an offered biggest expenses limit alongside the section keys" do
    @user.update_columns(preferences: { "reports_section_order" => %w[net_worth] })

    assert @user.update_reports_preferences("reports_biggest_expenses_limit" => "5")
    assert_equal 5, @user.reload.preferences["reports_biggest_expenses_limit"]
    assert_equal %w[net_worth], @user.preferences["reports_section_order"]

    assert @user.update_reports_preferences("reports_biggest_expenses_limit" => "1000")
    assert_equal 5, @user.reload.preferences["reports_biggest_expenses_limit"]
  end

  private
    def transfer_plaid_credential(owner:)
      owner.family.plaid_credentials.create!(
        name: "Team #{SecureRandom.hex(3)}", owner: owner, environment: "sandbox",
        client_id: "client-#{SecureRandom.hex(4)}", secret: "secret-#{SecureRandom.hex(4)}"
      )
    end

    # A connection whose one account belongs to `owner`, so it moves with them.
    def transfer_plaid_item(owner:, plaid_credential:)
      family = owner.family
      account = Account.create!(family: family, owner: owner, name: "Keys Checking", balance: 100, currency: "USD", accountable: Depository.new)
      plaid_item = PlaidItem.create!(family: family, owner: owner, plaid_credential: plaid_credential,
        plaid_id: "item_keys_#{SecureRandom.hex(4)}", access_token: "token", name: "Keys Bank")
      plaid_account = PlaidAccount.create!(plaid_item: plaid_item, plaid_id: "acct_keys_#{SecureRandom.hex(4)}",
        name: "Keys Checking", plaid_type: "depository", currency: "USD", current_balance: 100)
      AccountProvider.create!(account: account, provider: plaid_account)
      plaid_item
    end
end
