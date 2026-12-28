require "test_helper"

class BondPositionsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    enable_preview(@user)
    @account = accounts(:investment)
  end

  test "redirects users without preview access" do
    enable_preview(@user, false)

    get new_bond_position_path(account_id: @account.id)

    assert_redirected_to root_path
    assert_match(/preview/i, flash[:alert])
  end

  test "creates a position with a purchase entry and calculates maturity" do
    purchase_date = Date.new(2026, 3, 1)

    travel_to purchase_date do
      assert_difference [ "BondPosition.count", "Entry.count", "Transaction.count" ], 1 do
        assert_enqueued_jobs 1, only: SyncJob do
          post bond_positions_path, params: {
            account_id: @account.id,
            bond_position: {
              purchased_on: purchase_date,
              amount: 2500,
              term_months: 4,
              interest_rate: 4.75,
              subtype: "fixed_coupon",
              coupon_frequency: "quarterly",
              cusip: "912797KX4"
            }
          }
        end
      end
    end

    position = @account.bond_positions.find_by!(purchased_on: purchase_date, amount: 2500)
    assert_equal Date.new(2026, 7, 1), position.maturity_date
    assert_equal "912797KX4", position.cusip
    assert_equal purchase_date, position.entry.date
    assert_equal 2500.to_d, position.entry.amount
    assert_redirected_to account_path(@account)
  end

  test "creates a position from a product preset" do
    post bond_positions_path, params: {
      account_id: @account.id,
      bond_position: {
        purchased_on: Date.new(2026, 5, 1),
        amount: 1500,
        product_code: "us_t_note_2y",
        subtype: "zero_coupon",
        term_months: 6,
        interest_rate: 4.2,
        coupon_frequency: "at_maturity"
      }
    }

    position = @account.bond_positions.find_by!(amount: 1500)
    assert_equal "fixed_coupon", position.subtype
    assert_equal "semi_annual", position.coupon_frequency
    assert_equal 24, position.term_months
  end

  test "books the purchase in the account's currency whatever currency is posted" do
    post bond_positions_path, params: {
      account_id: @account.id,
      bond_position: valid_params.merge(amount: 800, currency: "EUR")
    }

    position = @account.bond_positions.find_by!(amount: 800)
    assert_equal @account.currency, position.entry.currency
  end

  test "rejects invalid params once, without a purchase" do
    assert_no_difference [ "BondPosition.count", "Entry.count" ] do
      post bond_positions_path, params: { account_id: @account.id, bond_position: valid_params.merge(amount: -1) }
    end

    assert_response :unprocessable_entity
    assert_select "p.text-destructive", text: "Amount must be greater than 0"
  end

  test "new and create are refused on a linked investment account" do
    Account.any_instance.stubs(:linked?).returns(true)

    get new_bond_position_path(account_id: @account.id)
    assert_redirected_to account_path(@account)
    assert_equal I18n.t("bond_positions.unsupported_account"), flash[:alert]

    assert_no_difference "BondPosition.count" do
      post bond_positions_path, params: { account_id: @account.id, bond_position: valid_params }
    end
    assert_redirected_to account_path(@account)
  end

  test "new is refused on a non-investment account" do
    get new_bond_position_path(account_id: accounts(:depository).id)

    assert_redirected_to account_path(accounts(:depository))
  end

  test "renders new, edit and the drawer" do
    position = create_position

    get new_bond_position_path(account_id: @account.id)
    assert_response :success

    get edit_bond_position_path(position)
    assert_response :success

    get bond_position_path(position)
    assert_response :success
    assert_select "turbo-frame#drawer"
    assert_select "h3", text: position.display_name
    assert_includes @response.body, I18n.t("bond_positions.show.delete")
  end

  test "updates a position and its purchase entry" do
    position = create_position(purchased_on: 2.months.ago.to_date)
    new_purchase_date = 6.weeks.ago.to_date

    assert_enqueued_jobs 1, only: SyncJob do
      patch bond_position_path(position), params: {
        bond_position: { purchased_on: new_purchase_date, amount: 1200, isin: "US912797KX45" }
      }
    end

    assert_redirected_to account_path(@account)
    position.reload
    assert_equal 1200.to_d, position.amount
    assert_equal "US912797KX45", position.isin
    assert_equal new_purchase_date, position.entry.date
    assert_equal 1200.to_d, position.entry.amount
  end

  test "update re-renders the drawer with the saved bond on invalid params" do
    position = create_position

    patch bond_position_path(position),
          params: { bond_position: { purchased_on: "" } },
          headers: { "Turbo-Frame" => "drawer" }

    assert_response :unprocessable_entity
    assert_select "turbo-frame#drawer p", text: /#{Regexp.escape(I18n.l(position.purchased_on))}/
  end

  test "destroys a position and its purchase entry" do
    position = create_position

    assert_difference [ "BondPosition.count", "Entry.count" ], -1 do
      assert_enqueued_jobs 1, only: SyncJob do
        delete bond_position_path(position)
      end
    end

    assert_redirected_to account_path(@account)
  end

  test "another family's bond is not found" do
    other_account = families(:empty).accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Investment.new)
    position = create_position(account: other_account)

    get bond_position_path(position)
    assert_response :not_found

    patch bond_position_path(position), params: { bond_position: { amount: 1 } }
    assert_response :not_found

    assert_no_difference "BondPosition.count" do
      delete bond_position_path(position)
    end
    assert_response :not_found
    assert_equal 1000.to_d, position.reload.amount
  end

  test "a read-only member can view a bond but not change it" do
    position = create_position
    member = users(:family_member)
    @account.account_shares.create!(user: member, permission: "read_only")
    enable_preview(member)
    sign_in member

    get bond_position_path(position)
    assert_response :success
    assert_select "form[action='#{bond_position_path(position)}']", count: 0

    patch bond_position_path(position), params: { bond_position: { amount: 1 } }
    assert_redirected_to account_path(@account)
    assert_equal 1000.to_d, position.reload.amount

    assert_no_difference "BondPosition.count" do
      delete bond_position_path(position)
    end

    assert_no_difference "BondPosition.count" do
      post bond_positions_path, params: { account_id: @account.id, bond_position: valid_params }
    end
  end

  test "holdings tab lists bonds purchased by today" do
    create_position
    create_position(purchased_on: Date.current + 5.days, amount: 777)

    get holdings_path(account_id: @account.id)

    assert_response :success
    assert_includes @response.body, I18n.t("bond_positions.subtypes.fixed_coupon")
    assert_not_includes @response.body, "$777"
  end

  test "holdings name a bond by its product and say when it matured" do
    travel_to(40.days.ago) { create_position(product_code: "us_t_bill_4w", purchased_on: Date.current) }
    matured_on = I18n.l(@account.bond_positions.sole.maturity_date)

    get holdings_path(account_id: @account.id)

    assert_select "a", text: "US T-Bill (4 weeks)"
    assert_includes @response.body, "Matured #{matured_on}"
    assert_not_includes @response.body, "Matures #{matured_on}"
  end

  test "without the preview a bond in the holdings is plain text, not a link to its drawer" do
    create_position(product_code: "us_t_note_2y")
    enable_preview(@user, false)

    get holdings_path(account_id: @account.id)

    assert_response :success
    assert_select "p", text: "US T-Note (2 years)"
    assert_select "a", text: "US T-Note (2 years)", count: 0
    assert_select "a[href^='/bond_positions/']", count: 0
  end

  test "a settled bond leaves the holdings and opens read-only" do
    position = create_position(purchased_on: 2.years.ago.to_date, amount: 4321)
    assert position.settled?

    get holdings_path(account_id: @account.id)
    assert_not_includes @response.body, "$4,321"

    get bond_position_path(position)
    assert_response :success
    assert_includes @response.body, ERB::Util.h(I18n.t("bond_positions.show.settled_hint"))
    assert_includes @response.body, I18n.t("bond_positions.show.delete_settled_subtitle")
    assert_select "form[action='#{bond_position_path(position)}'] input[name='bond_position[amount]']", count: 0

    get edit_bond_position_path(position)
    assert_redirected_to account_path(@account)

    patch bond_position_path(position), params: { bond_position: { amount: 9999 } }
    assert_redirected_to account_path(@account)
    assert_equal I18n.t("bond_positions.settled_error"), flash[:alert]
    assert_equal BigDecimal("4321"), position.reload.amount
  end

  test "destroying a settled bond removes its purchase and settlement" do
    position = create_position(purchased_on: 2.years.ago.to_date)

    assert_difference [ "BondPosition.count" ], -1 do
      assert_difference "Entry.count", -2 do
        delete bond_position_path(position)
      end
    end
  end

  test "the export dialog says bonds aren't exported to a family holding them" do
    get new_family_export_path
    assert_not_includes @response.body, ERB::Util.h(I18n.t("family_exports.new.bond_positions_excluded"))

    create_position

    get new_family_export_path
    assert_includes @response.body, ERB::Util.h(I18n.t("family_exports.new.bond_positions_excluded"))
  end

  test "account activity menu offers a new bond only on manual investment accounts with the preview" do
    get account_path(@account)
    assert_select "a[href='#{new_bond_position_path(account_id: @account.id)}']"

    get account_path(accounts(:depository))
    assert_select "a[href^='/bond_positions/new']", count: 0

    enable_preview(@user, false)
    get account_path(@account)
    assert_select "a[href^='/bond_positions/new']", count: 0
    enable_preview(@user)

    Account.any_instance.stubs(:linked?).returns(true)
    get account_path(@account)
    assert_select "a[href^='/bond_positions/new']", count: 0
  end

  test "the transaction drawer of a bond purchase locks its date and links to the bond" do
    position = create_position

    get transaction_path(position.entry)

    assert_response :success
    assert_select "a[href='#{bond_position_path(position)}']"
    assert_select "input[type=date][name='entry[date]'][disabled]"
  end

  test "a bond purchase's date can't be changed from the transaction drawer" do
    position = create_position
    original_date = position.entry.date

    patch transaction_path(position.entry), params: { entry: { date: original_date - 1.day } }

    assert_response :unprocessable_entity
    assert_equal original_date, position.entry.reload.date
  end

  test "transaction list marks a bond purchase with a DS tooltip, not a title" do
    position = create_position

    get transactions_path

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(position.entry.transaction, "category_menu_mobile")}" do
      assert_select "[role=tooltip]", text: I18n.t("transactions.show.bond")
      assert_select ".sr-only", text: I18n.t("transactions.show.bond")
      assert_select "[title]", count: 0
    end
  end

  test "transaction lists label a bond purchase as a bond in both layouts" do
    create_position

    get transactions_path
    assert_select "span", text: /\A\s*#{I18n.t("transactions.show.bond")} • #{@account.name}\s*\z/

    @user.update!(preferences: @user.preferences.merge("transactions_compact" => true))
    get transactions_path
    assert_select "[role=tooltip]", text: /#{I18n.t("transactions.show.bond")}: #{@account.name}/
  end

  test "convert to trade refuses a bond purchase" do
    position = create_position

    get convert_to_trade_transaction_path(position.entry.transaction)

    assert_redirected_to transactions_path
    assert_equal I18n.t("transactions.convert_to_trade.errors.bond_position_movement"), flash[:alert]
  end

  private
    def enable_preview(user, enabled = true)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => enabled))
    end

    def valid_params
      { purchased_on: Date.new(2026, 6, 1), amount: 1000, term_months: 12, interest_rate: 4, subtype: "fixed_coupon", coupon_frequency: "semi_annual" }
    end

    def create_position(account: @account, purchased_on: 1.month.ago.to_date, amount: 1000, **attributes)
      account.bond_positions.build(
        purchased_on: purchased_on,
        amount: amount,
        term_months: 12,
        interest_rate: 4.0,
        subtype: "fixed_coupon",
        coupon_frequency: "semi_annual",
        **attributes
      ).tap(&:save_with_purchase_entry!)
    end
end
