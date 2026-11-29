require "test_helper"

class BunqAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = BunqItem.create!(family: @family, name: "bunq", api_key: "sandbox_bunq_api_key")
    @bunq_account = BunqAccount.create!(
      bunq_item: @item,
      bunq_account_id: "7777777",
      name: "bunq Main",
      currency: "EUR",
      current_balance: 1500.25
    )
  end

  test "stores an outgoing payment as a positive expense" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment(value: "-12.50") ])

    result = BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert result[:success]
    entry = account.reload.entries.sole
    assert_equal 12.5, entry.amount.to_f
    assert_equal "26174613", entry.external_id
    assert_equal "Groceries", entry.name
  end

  test "stores an incoming payment as a negative amount" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment(id: 99, value: "250.00", description: "Salary") ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal(-250.0, account.reload.entries.sole.amount.to_f)
  end

  test "records the counterparty and the balance bunq reported after the payment" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    metadata = account.reload.entries.sole.transaction.extra.fetch("bunq")
    assert_equal "ALBERT HEIJN", metadata["counterparty_name"]
    assert_equal "NL00INGB0000000000", metadata["counterparty_iban"]
    assert_equal "1487.75", metadata["balance_after_mutation"]
    assert_equal "BUNQ", metadata["type"]
  end

  test "keeps a foreign-currency payment in its own currency and records the pair" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment(value: "-9.99", currency: "USD") ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    entry = account.reload.entries.sole
    assert_equal "USD", entry.currency
    assert_equal 9.99, entry.amount.to_f

    metadata = entry.transaction.extra.fetch("bunq")
    assert_equal "EUR", metadata["account_currency"]
    assert_equal "USD", metadata["fx_from"]
    assert_equal "9.99", metadata["fx_amount"]
  end

  # The payload below is a verbatim recording of the bunq sandbox response for the
  # Sugar Daddy request-inquiry the provider was verified against, so this replays the
  # same case the live run proved.
  test "imports a recorded sandbox payment" do
    account = link
    recorded = JSON.parse(Rails.root.join("test/fixtures/files/bunq/payments.json").read)
    @bunq_account.update!(raw_transactions_payload: recorded)

    result = BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert result[:success]
    entry = account.reload.entries.sole
    assert_equal "37039672", entry.external_id
    assert_equal "bunq", entry.source
    assert_equal(-88.0, entry.amount.to_f)
    assert_equal "EUR", entry.currency
    assert_equal "Sure sandbox probe", entry.name
    assert_equal "Sugar Daddy", entry.transaction.extra.dig("bunq", "counterparty_name")
    assert_equal "88.00", entry.transaction.extra.dig("bunq", "balance_after_mutation")
  end

  test "re-syncing the same payments does not duplicate them" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment ])

    2.times { BunqAccount::Transactions::Processor.new(@bunq_account).process }

    assert_equal 1, account.reload.entries.count
  end

  test "skips a payment without an id instead of failing the account" do
    link
    @bunq_account.update!(raw_transactions_payload: [ payment.except("id") ])

    result = BunqAccount::Transactions::Processor.new(@bunq_account).process

    refute result[:success]
    assert_equal 0, result[:imported]
  end

  private

    def link
      account = Account.create!(
        family: @family,
        name: "bunq Main",
        accountable: Depository.new(subtype: "checking"),
        balance: 0,
        currency: "EUR"
      )
      AccountProvider.create!(account: account, provider: @bunq_account)
      @bunq_account.reload
      account
    end

    def payment(id: 26_174_613, value: "-12.50", currency: "EUR", description: "Groceries")
      {
        "id" => id,
        "created" => "2026-11-20 09:16:50.008916",
        "updated" => "2026-11-20 09:16:50.008916",
        "monetary_account_id" => 2_428_053,
        "amount" => { "value" => value, "currency" => currency },
        "description" => description,
        "type" => "BUNQ",
        "sub_type" => "PAYMENT",
        "merchant_reference" => nil,
        "counterparty_alias" => {
          "iban" => "NL00INGB0000000000",
          "display_name" => "ALBERT HEIJN",
          "is_light" => false
        },
        "balance_after_mutation" => { "value" => "1487.75", "currency" => "EUR" }
      }
    end
end
