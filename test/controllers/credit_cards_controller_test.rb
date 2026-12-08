require "test_helper"

class CreditCardsControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:credit_card)
  end

  test "creates with credit card details" do
    assert_difference -> { Account.count } => 1,
      -> { CreditCard.count } => 1,
      -> { Valuation.count } => 1,
      -> { Entry.count } => 1 do
      post credit_cards_path, params: {
        account: {
          name: "New Credit Card",
          balance: 1000,
          currency: "USD",
          institution_name: "Amex",
          institution_domain: "americanexpress.com",
          notes: "Primary card",
          accountable_type: "CreditCard",
          accountable_attributes: {
            available_credit: 5000,
            minimum_payment: 25.51,
            apr: 15.99,
            expiration_date: 2.years.from_now.to_date,
            annual_fee: 99
          }
        }
      }
    end

    created_account = Account.order(:created_at).last

    assert_equal "New Credit Card", created_account.name
    assert_equal 1000, created_account.balance
    assert_equal "USD", created_account.currency
    assert_equal "Amex", created_account[:institution_name]
    assert_equal "americanexpress.com", created_account[:institution_domain]
    assert_equal "Primary card", created_account[:notes]
    assert_equal 5000, created_account.accountable.available_credit
    assert_equal 25.51, created_account.accountable.minimum_payment
    assert_equal 15.99, created_account.accountable.apr
    assert_equal 2.years.from_now.to_date, created_account.accountable.expiration_date
    assert_equal 99, created_account.accountable.annual_fee

    assert_redirected_to created_account
    assert_equal "Credit card account created", flash[:notice]
    assert_enqueued_with(job: SyncJob)
  end

  test "updates with credit card details" do
    assert_no_difference [ "Account.count", "CreditCard.count" ] do
      patch credit_card_path(@account), params: {
        account: {
          name: "Updated Credit Card",
          balance: 2000,
          currency: "USD",
          institution_name: "Chase",
          institution_domain: "chase.com",
          notes: "Updated notes",
          accountable_type: "CreditCard",
          accountable_attributes: {
            id: @account.accountable_id,
            available_credit: 6000,
            minimum_payment: 50,
            apr: 14.99,
            expiration_date: 3.years.from_now.to_date,
            annual_fee: 0
          }
        }
      }
    end

    @account.reload

    assert_equal "Updated Credit Card", @account.name
    assert_equal 2000, @account.balance
    assert_equal "Chase", @account[:institution_name]
    assert_equal "chase.com", @account[:institution_domain]
    assert_equal "Updated notes", @account[:notes]
    assert_equal 6000, @account.accountable.available_credit
    assert_equal 50, @account.accountable.minimum_payment
    assert_equal 14.99, @account.accountable.apr
    assert_equal 3.years.from_now.to_date, @account.accountable.expiration_date
    assert_equal 0, @account.accountable.annual_fee

    assert_redirected_to @account
    assert_equal "Credit card account updated", flash[:notice]
    assert_enqueued_with(job: SyncJob)
  end

  test "updates the statement cycle" do
    patch credit_card_path(@account), params: {
      account: {
        accountable_attributes: {
          id: @account.accountable_id,
          statement_close_day: 25,
          due_day: 5
        }
      }
    }

    assert_redirected_to @account
    assert_equal 25, @account.reload.credit_card.statement_close_day
    assert_equal 5, @account.credit_card.due_day
  end

  test "clearing the statement cycle stores blanks as no cycle" do
    @account.credit_card.update!(statement_close_day: 25, due_day: 5)

    patch credit_card_path(@account), params: {
      account: {
        accountable_attributes: {
          id: @account.accountable_id,
          statement_close_day: "",
          due_day: ""
        }
      }
    }

    assert_redirected_to @account
    assert_nil @account.reload.credit_card.statement_close_day
    assert_nil @account.credit_card.due_day
  end

  test "a statement cycle day outside the month is rejected" do
    patch credit_card_path(@account), params: {
      account: {
        accountable_attributes: {
          id: @account.accountable_id,
          statement_close_day: 45,
          due_day: 5
        }
      }
    }

    assert_response :unprocessable_entity
    assert_nil @account.reload.credit_card.statement_close_day
  end

  private
end
