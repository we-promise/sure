require "test_helper"

class BondPositionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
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
              subtype: "other",
              rate_type: "fixed",
              coupon_frequency: "at_maturity",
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
    assert_difference "BondPosition.count", 1 do
      post bond_positions_path, params: {
        account_id: @account.id,
        bond_position: {
          purchased_on: Date.new(2026, 5, 1),
          amount: 1500,
          product_code: "us_t_note_2y",
          subtype: "other",
          term_months: 6,
          interest_rate: 4.2,
          rate_type: "variable",
          coupon_frequency: "at_maturity"
        }
      }
    end

    position = BondPosition.order(:created_at).last
    assert_equal "fixed_coupon", position.subtype
    assert_equal "fixed", position.rate_type
    assert_equal "semi_annual", position.coupon_frequency
    assert_equal 24, position.term_months
  end

  test "a tax-sheltered account withholds no tax whatever the bond's own setting" do
    @account.accountable.update!(subtype: "roth_ira")

    post bond_positions_path, params: {
      account_id: @account.id,
      bond_position: {
        purchased_on: Date.new(2026, 6, 1),
        amount: 1000,
        term_months: 12,
        interest_rate: 4.0,
        subtype: "other",
        rate_type: "fixed",
        coupon_frequency: "at_maturity",
        tax_strategy: "standard",
        tax_rate: 19
      }
    }

    position = BondPosition.order(:created_at).last
    assert_equal "exempt", position.effective_tax_strategy
    assert_equal 0.to_d, position.settlement_tax_rate_percent
  end

  test "rejects invalid params" do
    assert_no_difference "BondPosition.count" do
      post bond_positions_path, params: {
        account_id: @account.id,
        bond_position: { purchased_on: Date.new(2026, 6, 1), amount: -1, subtype: "other" }
      }
    end

    assert_response :unprocessable_entity
  end

  test "new and create are refused on a linked investment account" do
    Account.any_instance.stubs(:linked?).returns(true)

    get new_bond_position_path(account_id: @account.id)
    assert_redirected_to account_path(@account)
    assert_equal I18n.t("bond_positions.unsupported_account"), flash[:alert]

    assert_no_difference "BondPosition.count" do
      post bond_positions_path, params: {
        account_id: @account.id,
        bond_position: { purchased_on: Date.current, amount: 1000, term_months: 12, interest_rate: 4, subtype: "other", rate_type: "fixed", coupon_frequency: "at_maturity" }
      }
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

  test "update re-renders the drawer on invalid params from the drawer" do
    position = create_position

    patch bond_position_path(position),
          params: { bond_position: { amount: -1 } },
          headers: { "Turbo-Frame" => "drawer" }

    assert_response :unprocessable_entity
    assert_select "turbo-frame#drawer"
  end

  test "drawer shows the saved purchase date when a blank one is rejected" do
    position = create_position

    patch bond_position_path(position),
          params: { bond_position: { purchased_on: "" } },
          headers: { "Turbo-Frame" => "drawer" }

    assert_response :unprocessable_entity
    assert_select "turbo-frame#drawer p", text: /#{Regexp.escape(I18n.l(position.purchased_on))}/
  end

  test "destroys an open position and its purchase entry" do
    position = create_position

    assert_difference [ "BondPosition.count", "Entry.count" ], -1 do
      assert_enqueued_jobs 1, only: SyncJob do
        delete bond_position_path(position)
      end
    end

    assert_redirected_to account_path(@account)
  end

  test "settled positions cannot be edited, updated or destroyed" do
    position = create_position(purchased_on: Date.new(2024, 1, 1), term_months: 12)
    position.settle_if_matured!(on: Date.new(2025, 2, 1))
    assert position.reload.closed_on.present?

    get edit_bond_position_path(position)
    assert_redirected_to account_path(@account)
    assert_equal I18n.t("bond_positions.settled_error"), flash[:alert]

    assert_no_changes -> { position.reload.amount } do
      patch bond_position_path(position), params: { bond_position: { amount: 9999 } }
    end

    assert_no_difference "BondPosition.count" do
      delete bond_position_path(position)
    end
    assert_equal I18n.t("bond_positions.settled_error"), flash[:alert]
  end

  test "deleting a settled position's purchase entry shows the guard message" do
    position = create_position(purchased_on: Date.new(2024, 1, 1), term_months: 12)
    position.settle_if_matured!(on: Date.new(2025, 2, 1))

    assert_no_difference "Entry.count" do
      delete transaction_path(position.entry)
    end

    assert_redirected_to account_path(@account)
    assert_equal I18n.t("activerecord.errors.models.entry.attributes.base.settled_bond_position"), flash[:alert]
  end

  test "holdings tab lists open positions" do
    create_position

    get holdings_path(account_id: @account.id)

    assert_response :success
    assert_includes @response.body, I18n.t("bond_positions.subtypes.other")
  end

  test "account activity menu offers a new bond only on manual investment accounts" do
    get account_path(@account)
    assert_select "a[href='#{new_bond_position_path(account_id: @account.id)}']"

    get account_path(accounts(:depository))
    assert_select "a[href^='/bond_positions/new']", count: 0

    Account.any_instance.stubs(:linked?).returns(true)
    get account_path(@account)
    assert_select "a[href^='/bond_positions/new']", count: 0
  end

  test "holdings tab leaves out positions purchased after today" do
    create_position(purchased_on: Date.current + 5.days)

    get holdings_path(account_id: @account.id)

    assert_response :success
    assert_not_includes @response.body, I18n.t("bond_positions.subtypes.other")
  end

  test "the transaction drawer of a bond entry locks its date and links to the bond" do
    position = create_position

    get transaction_path(position.entry)

    assert_response :success
    assert_select "a[href='#{bond_position_path(position)}']"
    assert_select "input[type=date][name='entry[date]'][disabled]"
  end

  test "a bond entry's date can't be changed from the transaction drawer" do
    position = create_position
    original_date = position.entry.date

    patch transaction_path(position.entry), params: { entry: { date: original_date - 1.day } }

    assert_response :unprocessable_entity
    assert_equal original_date, position.entry.reload.date
  end

  test "convert to trade refuses a bond entry" do
    position = create_position

    get convert_to_trade_transaction_path(position.entry.transaction)

    assert_redirected_to transactions_path
    assert_equal I18n.t("transactions.convert_to_trade.errors.bond_position_movement"), flash[:alert]
  end

  test "destroy reports a position that settled after the controller's check" do
    position = create_position
    BondPosition.any_instance.stubs(:destroy_with_purchase_entry!).raises(BondPosition::SettledLotError)

    assert_no_difference "BondPosition.count" do
      delete bond_position_path(position)
    end

    assert_redirected_to account_path(@account)
    assert_equal I18n.t("bond_positions.settled_error"), flash[:alert]
  end

  private
    def create_position(purchased_on: 1.month.ago.to_date, term_months: 12)
      position = @account.bond_positions.create!(
        purchased_on: purchased_on,
        amount: 1000,
        term_months: term_months,
        interest_rate: 4.0,
        subtype: "other",
        rate_type: "fixed",
        coupon_frequency: "at_maturity",
        auto_close_on_maturity: true
      )
      position.create_purchase_entry!
      position
    end
end
