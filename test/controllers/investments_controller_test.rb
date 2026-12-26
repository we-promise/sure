require "test_helper"

class InvestmentsControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
  end

  test "the investment type select is labelled from the locale" do
    get new_investment_url
    assert_response :success
    assert_select "label[for=account_accountable_attributes_subtype]", text: "Investment type"
  end

  test "changing the method starts one sync of the account" do
    assert @account.cost_basis_average?
    Account.any_instance.expects(:sync_later).once

    patch investment_path(@account), params: { account: { cost_basis_method: "fifo" } }

    assert_redirected_to account_path(@account)
    assert @account.reload.cost_basis_fifo?
  end

  test "resubmitting the same method starts no sync" do
    Account.any_instance.expects(:sync_later).never

    patch investment_path(@account), params: { account: { name: "Renamed", cost_basis_method: "average" } }

    assert_redirected_to account_path(@account)
    assert_equal "Renamed", @account.reload.name
  end

  test "an unknown method is rejected" do
    Account.any_instance.expects(:sync_later).never

    patch investment_path(@account), params: { account: { cost_basis_method: "lofo" } }

    assert_response :unprocessable_entity
    assert @account.reload.cost_basis_average?
  end

  test "the method select is on the form of an account that supports trades, and only there" do
    get edit_investment_path(@account)
    assert_select "select[name='account[cost_basis_method]'] option", count: 2

    get edit_depository_path(accounts(:depository))
    assert_response :success
    assert_select "select[name='account[cost_basis_method]']", count: 0
  end

  test "hifo and lifo are offered on the form only with preview features on" do
    get edit_investment_path(@account)
    assert_select "select[name='account[cost_basis_method]'] option[value=hifo]", count: 0

    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    get edit_investment_path(@account)
    assert_select "select[name='account[cost_basis_method]'] option", count: 4
    assert_select "select[name='account[cost_basis_method]'] option[value=hifo]", text: "Highest cost first (HIFO)"
    assert_select "select[name='account[cost_basis_method]'] option[value=lifo]", text: "Last in, first out (LIFO)"
  end

  test "changing the method to hifo saves it and starts a sync" do
    Account.any_instance.expects(:sync_later).once

    patch investment_path(@account), params: { account: { cost_basis_method: "hifo" } }

    assert_redirected_to account_path(@account)
    assert @account.reload.cost_basis_hifo?
  end

  test "a new account starts on average whatever the form submits" do
    assert_difference "Account.count", 1 do
      post investments_path, params: {
        account: { name: "New brokerage", currency: "USD", balance: 1000, accountable_type: "Investment", cost_basis_method: "fifo" }
      }
    end

    assert Account.order(:created_at).last.cost_basis_average?
  end

  test "an account that does not support trades ignores a submitted method" do
    depository = accounts(:depository)
    Account.any_instance.expects(:sync_later).never

    patch depository_path(depository), params: { account: { cost_basis_method: "fifo" } }

    assert depository.reload.cost_basis_average?
  end

  # A linked account's provider sync overwrites any attribute not locked, so
  # a field edited on the form is locked whether or not the method changes.
  test "renaming a linked account locks its name, the method unchanged" do
    AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    assert_not @account.locked?(:name)

    patch investment_path(@account), params: { account: { name: "Renamed", cost_basis_method: "average" } }

    assert_redirected_to account_path(@account)
    assert @account.reload.locked?(:name)
  end

  test "renaming a linked account locks its name, the method changed" do
    AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    assert_not @account.locked?(:name)

    patch investment_path(@account), params: { account: { name: "Renamed", cost_basis_method: "fifo" } }

    assert_redirected_to account_path(@account)
    @account.reload
    assert @account.locked?(:name)
    assert @account.cost_basis_fifo?
  end

  # The method is saved before the sync restates the sales. Until then the
  # stored disposals are the old method's, so the gain is unknown rather than
  # the old method's figure under the new one's name.
  test "after a switch between lot methods a sale's gain is unknown until the sync" do
    [ [ "fifo", "hifo", 15, -5 ], [ "fifo", "lifo", 15, -5 ], [ "hifo", "fifo", -5, 15 ], [ "lifo", "fifo", -5, 15 ] ].each do |from, to, old, new|
      account, sale = sale_from_two_lots(method: from)
      assert_equal old, gain(sale), from

      patch investment_path(account), params: { account: { cost_basis_method: to } }
      assert_redirected_to account_path(account)
      assert account.syncs.sole.pending?, "the job has not run"
      assert_nil gain(sale), "#{from} to #{to}"

      Account::Syncer.any_instance.stubs(:import_market_data)
      perform_enqueued_jobs only: SyncJob
      assert account.syncs.sole.completed?
      assert_equal new, gain(sale), to
    end
  end

  test "the gain stays unknown when the sync after a switch fails" do
    account, sale = sale_from_two_lots(method: "fifo")

    patch investment_path(account), params: { account: { cost_basis_method: "hifo" } }
    Account::Syncer.any_instance.stubs(:perform_sync).raises(StandardError, "provider down")
    perform_enqueued_jobs only: SyncJob

    assert account.syncs.sole.failed?
    assert_nil gain(sale)
  end

  test "saving the form with the same method keeps a sale's gain" do
    account, sale = sale_from_two_lots(method: "fifo")

    patch investment_path(account), params: { account: { name: "Renamed", cost_basis_method: "fifo" } }

    assert_equal "Renamed", account.reload.name
    assert_equal 15, gain(sale)
  end

  private
    # One share at $10 and one at $30, then one sold at $25.
    def sale_from_two_lots(method:)
      account = @user.family.accounts.create!(name: "Lots", balance: 1000, currency: "USD", owner: @user,
        accountable: Investment.new, cost_basis_method: method)
      security = Security.create!(ticker: "TWO#{SecureRandom.hex(3)}", name: "Two lots")
      create_trade(security, account: account, qty: 1, price: 10, date: 9.days.ago.to_date)
      create_trade(security, account: account, qty: 1, price: 30, date: 8.days.ago.to_date)
      sale = create_trade(security, account: account, qty: -1, price: 25, date: 5.days.ago.to_date)
      Holding::Materializer.new(account.reload, strategy: :forward).materialize_holdings
      [ account, sale ]
    end

    def gain(sale)
      Trade.find(sale.entryable_id).realized_gain_loss&.value&.amount
    end
end
