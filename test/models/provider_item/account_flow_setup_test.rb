# frozen_string_literal: true

require "test_helper"

# Setup's opt-in extras, exercised through Lunch Flow: the extra fields a
# provider declares for each account, and the hook a skipped account reaches.
class ProviderItem::AccountFlowSetupTest < ActiveSupport::TestCase
  setup do
    @item = lunchflow_items(:one)
    @item.lunchflow_accounts.destroy_all
    @flow = LunchflowItem::AccountFlow.new(family: @item.family, item: @item)
  end

  test "setup saves a linked account's declared extra fields, and none by default" do
    @item.stubs(:sync_later)
    first = @item.lunchflow_accounts.create!(account_id: "extra-1", name: "First", currency: "USD", account_status: "reported")
    second = @item.lunchflow_accounts.create!(account_id: "extra-2", name: "Second", currency: "USD", account_status: "reported")
    extras = { first.id.to_s => { "account_status" => "chosen" }, second.id.to_s => { "account_status" => "chosen" } }

    @flow.complete_setup!(account_types: { first.id.to_s => "Depository" }, account_subtypes: {})
    @flow.complete_setup!(account_types: { second.id.to_s => "Depository" }, account_subtypes: {}, account_extras: extras)

    assert_equal "reported", first.reload.account_status
    assert_equal "chosen", second.reload.account_status
  end

  test "setup creates no account when its extra fields are invalid" do
    @item.expects(:sync_later).never
    provider_account = @item.lunchflow_accounts.create!(account_id: "invalid-1", name: "Invalid", currency: "USD")

    result = assert_no_difference([ "Account.count", "AccountProvider.count" ]) do
      @flow.complete_setup!(account_types: { provider_account.id.to_s => "Depository" }, account_subtypes: {},
                            account_extras: { provider_account.id.to_s => { "currency" => "" } })
    end

    assert_equal 1, result.failed_count
    assert_equal "USD", provider_account.reload.currency
  end

  test "setup remembers only an account the user chose to skip" do
    skipped = @item.lunchflow_accounts.create!(account_id: "skip-1", name: "Skipped", currency: "USD")
    blank = @item.lunchflow_accounts.create!(account_id: "skip-2", name: "Blank", currency: "USD")
    unsupported = @item.lunchflow_accounts.create!(account_id: "skip-4", name: "Unsupported", currency: "USD")
    linked = @item.lunchflow_accounts.create!(account_id: "skip-3", name: "Linked", currency: "USD")
    AccountProvider.create!(account: @item.family.accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Depository.new), provider: linked)
    remembered = []
    @flow.define_singleton_method(:remember_skipped_account) { |provider_account| remembered << provider_account }

    result = @flow.complete_setup!(
      account_types: { skipped.id.to_s => "skip", blank.id.to_s => "", unsupported.id.to_s => "Crypto", linked.id.to_s => "skip" },
      account_subtypes: {}
    )

    assert_equal [ skipped.id ], remembered.map(&:id)
    assert_equal 3, result.skipped_count, "a skip for an account already linked is not counted"
  end

  test "a skip that cannot be remembered is still a skip, and is logged" do
    @item.expects(:sync_later).once
    skipped = @item.lunchflow_accounts.create!(account_id: "skip-fail", name: "Skipped", currency: "USD")
    created = @item.lunchflow_accounts.create!(account_id: "create-1", name: "Created", currency: "USD")
    @flow.define_singleton_method(:remember_skipped_account) { |_provider_account| raise ActiveRecord::RecordNotSaved, "locked" }

    completion = assert_difference([ "Account.count", "DebugLogEntry.count" ], 1) do
      @flow.complete_setup_result(account_types: { skipped.id.to_s => "skip", created.id.to_s => "Depository" }, account_subtypes: {})
    end

    assert completion.success?
    assert_equal "Successfully created 1 account(s); 1 account(s) were skipped.", completion.message
    assert created.reload.account_provider.present?
    assert_equal "Account skip could not be saved", DebugLogEntry.order(:created_at).last.message
  end

  test "skipping every account is a successful setup" do
    skipped = @item.lunchflow_accounts.create!(account_id: "all-skip", name: "Skipped", currency: "USD")

    completion = @flow.complete_setup_result(account_types: { skipped.id.to_s => "skip" }, account_subtypes: {})

    assert completion.success?
    assert_equal "All accounts were skipped. No accounts were created.", completion.message
    assert_not @flow.complete_setup_result(account_types: {}, account_subtypes: {}).success?, "nothing submitted is not a success"
  end

  test "a setup with only blank or rejected types is not a success" do
    blank = @item.lunchflow_accounts.create!(account_id: "only-blank", name: "Blank", currency: "USD")
    unsupported = @item.lunchflow_accounts.create!(account_id: "only-unsupported", name: "Unsupported", currency: "USD")

    { blank: { blank.id.to_s => "" }, rejected: { unsupported.id.to_s => "Crypto" } }.each do |label, account_types|
      completion = @flow.complete_setup_result(account_types: account_types, account_subtypes: {})

      assert_not completion.success?, "#{label}: completed setup without a skip the user chose"
      assert_equal "All accounts were skipped. No accounts were created.", completion.message
    end
  end

  test "a failed account setup is recorded in the debug log" do
    provider_account = @item.lunchflow_accounts.create!(account_id: "log-1", name: "Logged", currency: "USD")
    Account.stubs(:create_and_sync).raises(ActiveRecord::RecordInvalid.new(Account.new))

    assert_difference("DebugLogEntry.count", 1) do
      @flow.complete_setup!(account_types: { provider_account.id.to_s => "Depository" }, account_subtypes: {})
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal [ "provider_sync", "error", "lunchflow", @item.family ], [ entry.category, entry.level, entry.provider_key, entry.family ]
    assert_equal [ @item.id, provider_account.id ], entry.metadata.values_at("lunchflow_item_id", "provider_account_id")
  end

  test "a stale skip for a linked or foreign account is not a completed setup" do
    linked = @item.lunchflow_accounts.create!(account_id: "stale-1", name: "Linked", currency: "USD")
    AccountProvider.create!(account: @item.family.accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Depository.new), provider: linked)
    foreign = lunchflow_items(:one).dup.tap { |item| item.save!(validate: false) }
                                   .lunchflow_accounts.create!(account_id: "foreign-1", name: "Foreign", currency: "USD")

    [ linked.id.to_s, foreign.id.to_s, SecureRandom.uuid ].each do |stale_id|
      completion = @flow.complete_setup_result(account_types: { stale_id => "skip" }, account_subtypes: {})

      assert_not completion.success?, "#{stale_id}: a stale skip completed setup"
      assert_equal "No accounts to set up.", completion.message
    end
  end

  test "a setup that fails outright is recorded in the debug log" do
    @flow.stubs(:complete_setup!).raises(ActiveRecord::RecordInvalid.new(Account.new))
    assert_difference("DebugLogEntry.count", 1) { assert_not @flow.complete_setup_result(account_types: {}, account_subtypes: {}).success? }

    @flow.stubs(:complete_setup!).raises(RuntimeError, "unexpected")
    assert_difference("DebugLogEntry.count", 1) { assert_not @flow.complete_setup_result(account_types: {}, account_subtypes: {}).success? }

    assert_equal [ "lunchflow", "RuntimeError" ], [ DebugLogEntry.order(:created_at).last.provider_key, DebugLogEntry.order(:created_at).last.metadata["error_class"] ]
  end

  test "a failed account fetch in setup is recorded in the debug log" do
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(Provider::Lunchflow::LunchflowError.new("down", :server_error))

    assert_difference("DebugLogEntry.count", 1) do
      assert_includes @flow.import_accounts_with_user_facing_error, I18n.t("provider_items.provider_errors.unavailable")
    end
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(RuntimeError, "unexpected")
    assert_difference("DebugLogEntry.count", 1) { @flow.import_accounts_with_user_facing_error }

    entry = DebugLogEntry.order(:created_at).last
    assert_equal [ "provider_sync", "lunchflow", @item.family, @item.id ], [ entry.category, entry.provider_key, entry.family, entry.metadata["lunchflow_item_id"] ]
  end

  test "an unlink that fails is recorded in the debug log" do
    provider_account = @item.lunchflow_accounts.create!(account_id: "unlink-1", name: "Unlink", currency: "USD")
    AccountProvider.create!(account: @item.family.accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Depository.new), provider: provider_account)
    AccountProvider.any_instance.stubs(:destroy!).raises(ActiveRecord::RecordNotDestroyed, "locked")

    results = assert_difference("DebugLogEntry.count", 1) { @item.unlink_all! }

    assert results.first[:error].present?
    entry = DebugLogEntry.order(:created_at).last
    assert_equal [ "lunchflow", @item.family, provider_account.id ], [ entry.provider_key, entry.family, entry.metadata["provider_account_id"] ]
  end
end
