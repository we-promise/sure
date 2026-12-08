# frozen_string_literal: true

require "test_helper"

# Tests PluggyItem::AutoSetup — the first-sync auto-account-creation PORO. Proves
# that unlinked PluggyAccounts become real Accounts with the accountable type
# inferred from PluggyAccount#suggested_setup_account_type, that the
# AccountProvider link is wired (so has_completed_initial_setup? flips true), and
# that a second call is a no-op — the idempotency property that lets every
# subsequent sync skip auto-setup and fall through to the manual wizard.
class PluggyItem::AutoSetupTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = PluggyItem.create!(
      family: families(:dylan_family),
      name: "AutoSetup Pluggy",
      client_id: "test_client",
      client_secret: "test_secret",
      pluggy_item_id: "item-auto-setup",
      status: :good
    )
  end

  test "creates Accounts with inferred accountable types for unlinked PluggyAccounts" do
    bank_pa    = @pluggy_item.pluggy_accounts.create!(account_id: "bank-1",  name: "Checking",  currency: "USD", account_type: "credit",     current_balance: 1_000)
    loan_pa    = @pluggy_item.pluggy_accounts.create!(account_id: "loan-1",  name: "Mortgage",  currency: "USD", account_type: "mortgage",   current_balance: 250_000)
    invest_pa  = @pluggy_item.pluggy_accounts.create!(account_id: "inv-1",   name: "Brokerage", currency: "USD", account_type: "investment", current_balance: 50_000)
    unknown_pa = @pluggy_item.pluggy_accounts.create!(account_id: "unk-1",   name: "Mystery",   currency: "USD", account_type: "whatever",  current_balance: 100)

    assert_difference -> { @pluggy_item.family.accounts.count }, +4 do
      PluggyItem::AutoSetup.new(@pluggy_item).call
    end

    # Bucket → accountable mapping mirrors ACCOUNTABLE_CLASS_NAMES in the PORO,
    # which is itself driven by suggested_setup_account_type's substring match.
    assert_equal "CreditCard", bank_pa.reload.account.accountable_type
    assert_equal "Loan",        loan_pa.reload.account.accountable_type
    assert_equal "Investment",  invest_pa.reload.account.accountable_type
    assert_equal "Depository",  unknown_pa.reload.account.accountable_type

    # Auto-setup books the balance PluggyAccount::Processor#upsert_balance
    # writes on every sync: a card's as reported (what is owed), a loan's negated.
    assert_equal(1_000,     bank_pa.reload.account.balance)
    assert_equal(-250_000,  loan_pa.reload.account.balance)
    assert_equal(50_000,     invest_pa.reload.account.balance)
    assert_equal(100,        unknown_pa.reload.account.balance)

    # Once linked, has_completed_initial_setup? is true → the syncer guard skips
    # auto-setup on every subsequent sync.
    assert_predicate @pluggy_item.reload, :has_completed_initial_setup?
  end

  test "a bank account is set up with the subtype Pluggy names" do
    savings = @pluggy_item.pluggy_accounts.create!(account_id: "poupanca-1", name: "Poupança", currency: "BRL", account_type: "BANK", current_balance: 10,
                                                   raw_payload: { "type" => "BANK", "subtype" => "SAVINGS_ACCOUNT" })
    checking = @pluggy_item.pluggy_accounts.create!(account_id: "conta-1", name: "Conta", currency: "BRL", account_type: "BANK", current_balance: 10,
                                                    raw_payload: { "type" => "BANK", "subtype" => "CHECKING_ACCOUNT" })

    PluggyItem::AutoSetup.new(@pluggy_item).call

    assert_equal "savings", savings.reload.account.accountable.subtype
    assert_equal "checking", checking.reload.account.accountable.subtype
  end

  test "is idempotent — a second call creates no new accounts" do
    @pluggy_item.pluggy_accounts.create!(account_id: "bank-1", name: "Checking", currency: "USD", account_type: "credit", current_balance: 1_000)

    PluggyItem::AutoSetup.new(@pluggy_item).call
    created = @pluggy_item.family.accounts.count

    assert_no_difference -> { @pluggy_item.family.accounts.count } do
      PluggyItem::AutoSetup.new(@pluggy_item).call
    end

    assert_equal created, @pluggy_item.family.accounts.count
  end

  test "skips already-linked PluggyAccounts" do
    bank_pa = @pluggy_item.pluggy_accounts.create!(account_id: "bank-1", name: "Checking", currency: "USD", account_type: "credit", current_balance: 1_000)
    existing = @pluggy_item.family.accounts.create!(name: "Existing Checking", balance: 500, currency: "USD", accountable: Depository.new)
    bank_pa.ensure_account_provider!(existing)

    assert_no_difference -> { @pluggy_item.family.accounts.count } do
      PluggyItem::AutoSetup.new(@pluggy_item).call
    end

    assert_equal existing, bank_pa.reload.account
  end

  test "per-account rescue keeps a bad row from aborting the parent setup" do
    good_pa = @pluggy_item.pluggy_accounts.create!(account_id: "good-1", name: "Good", currency: "USD", account_type: "credit", current_balance: 1_000)
    bad_pa  = @pluggy_item.pluggy_accounts.create!(account_id: "bad-1",  name: "Bad",  currency: "USD", account_type: "credit", current_balance: 1_000)

    # Simulate a per-row failure BEFORE account creation (no orphan Account left
    # behind): isolates the rescue question — does the good row still link?
    # PluggyItem#unlinked_pluggy_accounts issues a fresh SQL query and returns
    # newly-instantiated PluggyAccount objects, so a per-instance stub placed on
    # the local bad_pa reference would not fire on the records the PORO actually
    # iterates — the rescue path would never run. Stub the relation to return
    # these exact instances (the same idiom syncer_test.rb uses for
    # linked_pluggy_accounts) so the instance stub takes effect under the same
    # iteration the PORO uses in production.
    @pluggy_item.stubs(:unlinked_pluggy_accounts).returns([ good_pa, bad_pa ])
    bad_pa.stubs(:suggested_setup_account_type).raises(StandardError, "boom")

    assert_difference -> { @pluggy_item.family.accounts.count }, +1 do
      PluggyItem::AutoSetup.new(@pluggy_item).call
    end

    assert good_pa.reload.account_provider.present?
    assert_nil bad_pa.reload.account_provider
  ensure
    @pluggy_item.unstub(:unlinked_pluggy_accounts)
    bad_pa.unstub(:suggested_setup_account_type)
  end

  test "money a bank account reserves is set up on any sync, as savings named after its bank" do
    @pluggy_item.update!(name: "Mercado Pago", institution_name: "MeuPluggy")
    linked = @pluggy_item.pluggy_accounts.create!(account_id: "acc-mp", name: "Mercado Pago", currency: "BRL", account_type: "BANK", current_balance: 100)
    linked.ensure_account_provider!(@pluggy_item.family.accounts.create!(name: "Mercado Pago · Conta", balance: 100, currency: "BRL", accountable: Depository.new))
    reserved = @pluggy_item.pluggy_accounts.create!(account_id: "reserved-res-1", name: "Cofrinho da virada", currency: "BRL", account_type: "BANK", current_balance: 50.5)
    other = @pluggy_item.pluggy_accounts.create!(account_id: "acc-new", name: "Nova", currency: "BRL", account_type: "BANK", current_balance: 1)

    PluggyItem::AutoSetup.new(@pluggy_item).set_up_reserved_balances

    account = reserved.reload.current_account
    assert_equal "Mercado Pago · Cofrinho da virada", account.name
    assert_equal "Depository", account.accountable_type
    assert_equal "savings", account.accountable.subtype
    assert_equal 50.5, account.balance
    assert_nil other.reload.account_provider, "other accounts reported after the first sync still wait for the wizard"
  end

  test "accounts belong to whoever connected the bank and follow the household's sharing default" do
    @pluggy_item.update!(owner: users(:family_member))
    @pluggy_item.family.update!(default_account_sharing: "shared")
    pluggy_account = @pluggy_item.pluggy_accounts.create!(account_id: "own-1", name: "Conta", currency: "BRL", account_type: "BANK", current_balance: 10)

    PluggyItem::AutoSetup.new(@pluggy_item).call

    account = pluggy_account.reload.account
    assert_equal users(:family_member), account.owner
    assert account.account_shares.exists?(user: users(:family_admin))
  end

  test "a private household gets no shares" do
    @pluggy_item.family.update!(default_account_sharing: "private")
    pluggy_account = @pluggy_item.pluggy_accounts.create!(account_id: "priv-1", name: "Conta", currency: "BRL", account_type: "BANK", current_balance: 10)

    PluggyItem::AutoSetup.new(@pluggy_item).call

    assert_empty pluggy_account.reload.account.account_shares
  end

  test "a failed link rolls back its account and is logged for support" do
    pluggy_account = @pluggy_item.pluggy_accounts.create!(account_id: "link-1", name: "Conta", currency: "BRL", account_type: "BANK", current_balance: 10)
    @pluggy_item.stubs(:unlinked_pluggy_accounts).returns([ pluggy_account ])
    pluggy_account.stubs(:ensure_account_provider!).raises(ActiveRecord::RecordInvalid)

    assert_no_difference -> { @pluggy_item.family.accounts.count } do
      assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
        PluggyItem::AutoSetup.new(@pluggy_item).call
      end
    end
  end
end
