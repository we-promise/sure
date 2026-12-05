require "test_helper"

class ZakatControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    @family = families(:dylan_family)
    Zakat::MetalPrice.create!(metal: "gold", date: Date.current - 30, price_per_gram: 65.7, currency: @family.currency, source: "manual")
    ensure_tailwind_build
  end

  def private_account(owner:, name:)
    account = Account.create!(family: @family, owner: owner, accountable: Depository.new, name: name,
                              currency: @family.currency, balance: 10_000)
    account.account_shares.destroy_all
    account.balances.create!(date: Date.current - 400, balance: 10_000, start_cash_balance: 10_000, currency: account.currency)
    account
  end

  test "requires sign in" do
    get zakat_url
    assert_redirected_to new_session_url
  end

  test "renders the estimate with the Shafi'i preset by default" do
    sign_in @admin

    get zakat_url

    assert_response :success
    assert_select "#zakat_result"
    assert_select "[data-testid=zakat-due]"
    assert_select "#zakat_comparison"
    assert_select "#zakat_ask_scholar"
  end

  test "lists the setup steps until they are all done" do
    sign_in @member

    get zakat_url

    assert_select "#zakat_setup"
  end

  test "renders for a user with no zakat settings yet" do
    sign_in @member
    assert_nil @member.zakat_profile

    get zakat_url

    assert_response :success
  end

  test "the madhab toggle switches the preset without saving it" do
    sign_in @admin

    get zakat_url(madhab: "hanafi")

    assert_response :success
    assert_nil @admin.reload.zakat_profile
  end

  test "viewing keeps a snapshot but previewing the other preset does not" do
    sign_in @admin

    assert_difference -> { @admin.zakat_snapshots.count }, 1 do
      get zakat_url
    end
    assert_no_difference -> { @admin.zakat_snapshots.count } do
      get zakat_url
      get zakat_url(madhab: "hanafi")
    end
  end

  test "a what-if run changes nothing saved" do
    sign_in @admin

    assert_no_difference -> { @admin.zakat_snapshots.count } do
      get zakat_url(what_if: { extra_amount: 50_000, calendar: "gregorian" })
    end

    assert_response :success
    assert_select "#zakat_what_if"
    assert_nil @admin.reload.zakat_profile
  end

  test "explains a change after balances move" do
    account = private_account(owner: @admin, name: "Changing savings")
    sign_in @admin
    get zakat_url

    account.balances.create!(date: Date.current - 1, balance: 20_000, start_cash_balance: 20_000, currency: account.currency)
    get zakat_url

    assert_select "#zakat_changes"
    assert_includes response.body, "Changing savings"
  end

  test "an unknown madhab falls back to the profile" do
    sign_in @admin
    Zakat::Calculator.expects(:new).with(@admin, as_of: Date.current, madhab: nil, overrides: {}).returns(stub(result: Zakat::Result.sample))
    # The comparison card adds the other preset (the sample result is Shafi'i).
    Zakat::Calculator.expects(:new).with(@admin, as_of: Date.current, madhab: "hanafi", overrides: {}).returns(stub(result: Zakat::Result.sample))

    get zakat_url(madhab: "maliki")

    assert_response :success
  end

  test "never shows another user's private account" do
    secret = private_account(owner: @admin, name: "Admin secret savings")
    sign_in @member

    get zakat_url

    assert_response :success
    assert_not_includes response.body, secret.name
  end

  test "shows the user's own account in the breakdown" do
    mine = private_account(owner: @admin, name: "Admin zakat savings")
    sign_in @admin

    get zakat_url

    assert_includes response.body, mine.name
  end
end
