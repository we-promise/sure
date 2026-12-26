# frozen_string_literal: true

require "test_helper"

class OpenfeedAccountTest < ActiveSupport::TestCase
  setup do
    @openfeed_account = openfeed_accounts(:everyday)
  end

  test "maps each product category to an account type" do
    {
      "TRANS_AND_SAVINGS_ACCOUNTS" => "Depository",
      "TRAVEL_CARDS" => "Depository",
      "REGULATED_TRUST_ACCOUNTS" => "Depository",
      "TERM_DEPOSITS" => "Depository",
      "CRED_AND_CHRG_CARDS" => "CreditCard",
      "RESIDENTIAL_MORTGAGES" => "Loan",
      "BUSINESS_LOANS" => "Loan",
      "OVERDRAFTS" => "Loan",
      "PERS_LOANS" => "Loan",
      "MARGIN_LOANS" => "Loan",
      "LEASES" => "Loan",
      "TRADE_FINANCE" => "Loan"
    }.each do |category, accountable_type|
      assert_equal accountable_type, OpenfeedAccount.accountable_type_for("productCategory" => category), category
    end

    assert_nil OpenfeedAccount.accountable_type_for("productCategory" => "SOMETHING_NEW")
    assert_nil OpenfeedAccount.accountable_type_for({})
  end

  test "a new loan account starts with the matching subtype" do
    assert_equal({ subtype: "mortgage" }, accountable_attributes_for("RESIDENTIAL_MORTGAGES", "Loan"))
    assert_equal({ subtype: "cd" }, accountable_attributes_for("TERM_DEPOSITS", "Depository"))
  end

  test "a new account keeps the subtype chosen in setup" do
    assert_equal({ subtype: "home_equity" }, accountable_attributes_for("RESIDENTIAL_MORTGAGES", "Loan", { subtype: "home_equity" }))
  end

  test "a new account gets no subtype without a matching default" do
    assert_empty accountable_attributes_for("TRANS_AND_SAVINGS_ACCOUNTS", "Depository")
    assert_empty accountable_attributes_for("SOMETHING_NEW", "Loan")
    assert_empty accountable_attributes_for("RESIDENTIAL_MORTGAGES", "Depository")
  end

  test "takes the name and bank from the account payload" do
    payload = {
      "accountId" => "x",
      "displayName" => "Everyday",
      "providerName" => "ANZ",
      "productCategory" => "TRANS_AND_SAVINGS_ACCOUNTS"
    }
    openfeed_account = openfeed_items(:one).openfeed_accounts.new

    openfeed_account.upsert_from_openfeed!(payload)

    assert_equal "x", openfeed_account.account_id
    assert_equal "Everyday", openfeed_account.name
    assert_equal "ANZ", openfeed_account.provider
    assert_equal "ANZ", openfeed_account.institution_metadata["name"]
    assert_equal "TRANS_AND_SAVINGS_ACCOUNTS", openfeed_account.account_type
    assert_equal "AUD", openfeed_account.currency
    assert_equal payload, openfeed_account.raw_payload
  end

  test "an account payload without a currency keeps the stored one" do
    @openfeed_account.update!(currency: "NZD")

    @openfeed_account.upsert_from_openfeed!("accountId" => "acc_everyday", "displayName" => "Everyday")

    assert_equal "NZD", @openfeed_account.currency
  end

  test "defaults the currency to Australian dollars" do
    assert_equal "AUD", OpenfeedAccount.currency_for({})
    assert_equal "NZD", OpenfeedAccount.currency_for("currency" => "NZD")
  end

  test "a balance without an amount keeps the stored one and its date" do
    assert_no_changes -> { @openfeed_account.reload.values_at(:current_balance, :balance_fetched_at) } do
      @openfeed_account.upsert_balance!({ "currency" => "AUD", "availableBalance" => "8.25" }, fetched_at: 1.day.from_now)
    end

    assert_equal BigDecimal("8.25"), @openfeed_account.available_balance
  end

  test "a balance that cannot be read is refused without touching the stored one" do
    %w[NaN abc].each do |amount|
      assert_no_changes -> { @openfeed_account.reload.attributes } do
        error = assert_raises(Provider::Openfeed::Error) do
          @openfeed_account.upsert_balance!({ "currentBalance" => amount, "availableBalance" => "8.25", "currency" => "NZD" }, fetched_at: 1.day.from_now)
        end
        assert_not_includes error.message, amount
      end
    end
  end

  test "a currency without an amount does not relabel the stored balance" do
    @openfeed_account.upsert_balance!({ "currency" => "NZD" }, fetched_at: Time.current)
    assert_equal "AUD", @openfeed_account.currency

    @openfeed_account.update!(current_balance: nil)
    @openfeed_account.upsert_balance!({ "currency" => "NZD" }, fetched_at: Time.current)
    assert_equal "NZD", @openfeed_account.currency
  end

  test "stores the balances and currency the bank reports" do
    fetched_at = Time.utc(2026, 3, 10, 12)

    @openfeed_account.upsert_balance!({ "currentBalance" => "10.50", "availableBalance" => "8.25", "currency" => "NZD" }, fetched_at: fetched_at)

    assert_equal BigDecimal("10.50"), @openfeed_account.current_balance
    assert_equal BigDecimal("8.25"), @openfeed_account.available_balance
    assert_equal "NZD", @openfeed_account.currency
    assert_equal fetched_at, @openfeed_account.balance_fetched_at
  end

  test "keeps only the loan parts of the account detail" do
    loan_parts = { "lendingRates" => [ { "rate" => "0.066" } ], "loan" => { "repaymentType" => "PRINCIPAL_AND_INTEREST" } }

    @openfeed_account.upsert_account_details!(loan_parts.merge("specificAccount" => { "accountNumber" => "test-number" }), fetched_at: Time.current)

    assert_equal loan_parts, @openfeed_account.reload.raw_account_details_payload
  end

  test "what the bank sends is encrypted at rest" do
    skip "Active Record encryption is not configured" unless OpenfeedAccount.encryption_ready?

    columns = %w[raw_payload raw_transactions_payload raw_account_details_payload]
    @openfeed_account.update!(columns.index_with([ { "description" => "Corner shop" } ]))

    stored = OpenfeedAccount.connection.select_one("SELECT * FROM openfeed_accounts WHERE id = '#{@openfeed_account.id}'")
    columns.each do |column|
      assert_not_includes stored[column], "Corner shop", column
      assert_equal [ { "description" => "Corner shop" } ], @openfeed_account.reload.public_send(column), column
    end
  end

  test "a loan or card opens with its balance as money owed" do
    @openfeed_account.current_balance = -400_000

    assert_equal 400_000, @openfeed_account.balance_for("Loan")
    assert_equal 400_000, @openfeed_account.balance_for("CreditCard")
  end

  test "a loan or card in credit opens with a negative amount owed" do
    @openfeed_account.current_balance = 50

    assert_equal(-50, @openfeed_account.balance_for("Loan"))
    assert_equal(-50, @openfeed_account.balance_for("CreditCard"))
  end

  test "a deposit account opens with its balance as reported" do
    @openfeed_account.current_balance = -50

    assert_equal(-50, @openfeed_account.balance_for("Depository"))
  end

  test "an account without a balance opens at zero" do
    @openfeed_account.current_balance = nil

    assert_equal 0, @openfeed_account.balance_for("Depository")
    assert_equal 0, @openfeed_account.balance_for("Loan")
  end

  test "an account skipped in setup no longer awaits it" do
    item = openfeed_items(:one)
    skipped = openfeed_accounts(:home_loan)
    AccountProvider.create!(account: accounts(:depository), provider: @openfeed_account)
    waiting = item.openfeed_accounts.create!(account_id: "acc_waiting", name: "Waiting", currency: "AUD")

    skipped.update!(ignored: true)

    assert_equal [ waiting ], item.openfeed_accounts.needs_setup
    assert_equal 1, item.unlinked_accounts_count
    assert_equal 1, item.linked_accounts_count
    assert_equal 3, item.total_accounts_count
  end

  test "a start date can be blank, past or today" do
    freeze_time
    [ nil, "", 20.years.ago.to_date, @openfeed_account.openfeed_item.local_date ].each do |date|
      @openfeed_account.sync_start_date = date
      assert_predicate @openfeed_account, :valid?, date.inspect
    end
  end

  test "a start date cannot be in the future" do
    freeze_time
    @openfeed_account.sync_start_date = @openfeed_account.openfeed_item.local_date.tomorrow

    assert_not @openfeed_account.valid?
    assert @openfeed_account.errors.of_kind?(:sync_start_date, :less_than_or_equal_to)
  end

  test "a start date can be today by Sydney's calendar when the family has no zone" do
    @openfeed_account.openfeed_item.family.update!(timezone: nil)

    travel_to Time.utc(2026, 6, 30, 14) do
      @openfeed_account.sync_start_date = Date.new(2026, 7, 1)
      assert_predicate @openfeed_account, :valid?

      @openfeed_account.sync_start_date = Date.new(2026, 7, 2)
      assert_not @openfeed_account.valid?
      assert @openfeed_account.errors.of_kind?(:sync_start_date, :less_than_or_equal_to)
    end
  end

  test "an account without a connection is refused for that alone, even with a start date" do
    @openfeed_account.assign_attributes(openfeed_item: nil, sync_start_date: 6.months.ago.to_date)

    assert_not @openfeed_account.valid?
    assert_equal [ :openfeed_item ], @openfeed_account.errors.attribute_names
  end

  test "a start date that cannot be read is refused, not cleared" do
    @openfeed_account.update!(sync_start_date: 6.months.ago.to_date)
    @openfeed_account.sync_start_date = "not-a-date"

    assert_not @openfeed_account.valid?
    assert @openfeed_account.errors.of_kind?(:sync_start_date, :invalid)
  end

  test "a start date that cannot be read is refused when there was none" do
    assert_nil @openfeed_account.sync_start_date
    @openfeed_account.sync_start_date = "not-a-date"

    assert_not @openfeed_account.valid?
    assert @openfeed_account.errors.of_kind?(:sync_start_date, :invalid)
  end

  test "a stored account stays valid whether or not it has a start date" do
    [ nil, 6.months.ago.to_date ].each do |date|
      @openfeed_account.update!(sync_start_date: date)

      assert_predicate OpenfeedAccount.find(@openfeed_account.id), :valid?, date.inspect
    end
  end

  private

    def accountable_attributes_for(category, accountable_type, chosen = {})
      OpenfeedAccount.new(account_type: category)
        .new_account_attributes(accountable_type, { accountable_attributes: chosen })
        .fetch(:accountable_attributes)
    end
end
