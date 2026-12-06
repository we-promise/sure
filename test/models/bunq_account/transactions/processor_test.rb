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
    assert_equal "ALBERT HEIJN - Groceries", entry.name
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

  test "attributes a payment to a provider merchant named after the counterparty" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    merchant = account.reload.entries.sole.transaction.merchant
    assert_equal "ALBERT HEIJN", merchant.name
    assert_equal "ProviderMerchant", merchant.type
    assert_equal "bunq", merchant.source
  end

  test "reuses one merchant for a counterparty across payments and syncs" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment(id: 1), payment(id: 2) ])

    2.times { BunqAccount::Transactions::Processor.new(@bunq_account).process }

    merchant_ids = account.reload.entries.map { |entry| entry.transaction.merchant_id }.uniq
    assert_equal 1, merchant_ids.size
    assert_equal 1, ProviderMerchant.where(source: "bunq").count
  end

  test "treats counterparty names differing only in case as one merchant" do
    link
    @bunq_account.update!(raw_transactions_payload: [
      payment(id: 1, counterparty_name: "Albert Heijn"),
      payment(id: 2, counterparty_name: "ALBERT HEIJN")
    ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal [ "Albert Heijn" ], ProviderMerchant.where(source: "bunq").pluck(:name)
  end

  # A P2P payment is a person, not a shop: bunq labels the alias of another bunq user,
  # and that name must not land in the family's shared merchant list.
  test "a payment to a private person names the entry but creates no merchant" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [
      payment(counterparty_name: "Sidsel", label_user: { "display_name" => "Sidsel" })
    ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    entry = account.reload.entries.sole
    assert_equal "Sidsel - Groceries", entry.name, "the person still names the entry"
    assert_nil entry.transaction.merchant
    assert_empty ProviderMerchant.where(source: "bunq")
  end

  test "creates a merchant for a light bunq.me alias" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment(counterparty_name: "Sidsel", is_light: true) ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal "Sidsel", account.reload.entries.sole.transaction.merchant.name
  end

  test "imports a payment without a counterparty alias and leaves it merchant-less" do
    account = link
    payload = payment
    payload["counterparty_alias"] = nil
    @bunq_account.update!(raw_transactions_payload: [ payload ])

    result = BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert result[:success]
    assert_nil account.reload.entries.sole.transaction.merchant_id
  end

  test "imports a payment whose counterparty has no display name" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment(counterparty_name: "") ])

    result = BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert result[:success]
    entry = account.reload.entries.sole
    assert_equal "Groceries", entry.name
    assert_nil entry.transaction.merchant_id
    assert_empty ProviderMerchant.where(source: "bunq")
  end

  test "leaves a move between the connection's own accounts merchant-less" do
    account = link
    other = BunqAccount.create!(
      bunq_item: @item,
      bunq_account_id: "8888888",
      name: "bunq Savings",
      currency: "EUR",
      current_balance: 10,
      account_number: "NL00BUNQ0000000002"
    )
    @bunq_account.update!(raw_transactions_payload: [
      payment(counterparty_iban: other.account_number, counterparty_name: "B.O. Lorenzen")
    ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    entry = account.reload.entries.sole
    assert_equal "Groceries", entry.name
    assert_nil entry.transaction.merchant_id
    assert_empty ProviderMerchant.where(source: "bunq")
  end

  test "keeps the merchant a person replaced" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment ])
    BunqAccount::Transactions::Processor.new(@bunq_account).process

    entry = account.reload.entries.sole
    mine = ProviderMerchant.create!(provider_merchant_id: "manual", name: "My AH", source: "plaid")
    entry.transaction.update!(merchant: mine)
    entry.update!(user_modified: true)

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal mine.id, entry.reload.transaction.merchant_id
  end

  test "keeps a name a person set" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment ])
    BunqAccount::Transactions::Processor.new(@bunq_account).process

    entry = account.reload.entries.sole
    entry.update!(name: "My Hetzner bill", user_modified: true)

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal "My Hetzner bill", entry.reload.name
  end

  test "imports the payment when bunq's name cannot become a merchant" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [
      payment(counterparty_name: Merchant::NO_MERCHANT_FILTER_VALUE)
    ])

    result = BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert result[:success]
    assert_nil account.reload.entries.sole.transaction.merchant_id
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
    assert_equal "Sugar Daddy - Sure sandbox probe", entry.name
    assert_equal "Sugar Daddy", entry.transaction.extra.dig("bunq", "counterparty_name")
    assert_equal "88.00", entry.transaction.extra.dig("bunq", "balance_after_mutation")
  end

  # The documented `Payment` shape carries what the sandbox recording did not: the
  # payment's own type (FIS, not the wrapper name) and the alias detail bunq returns
  # for a counterparty with an avatar, a country and a merchant category code.
  test "stores the documented alias detail and the payment's own type" do
    account = link
    documented = JSON.parse(Rails.root.join("test/fixtures/files/bunq/payment_card.json").read)
    @bunq_account.update!(raw_transactions_payload: documented)

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    metadata = account.reload.entries.sole.transaction.extra.fetch("bunq")
    assert_equal "FIS", metadata["type"]
    assert_equal "5734", metadata["merchant_category_code"]
    assert_equal "DE", metadata["counterparty_country"]
    assert_equal "Hetzner Online GmbH", metadata["counterparty_label_user"]
    assert_equal "0f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8", metadata["counterparty_avatar_uuid"]
    assert_equal false, metadata["is_light"]
    refute metadata.key?("payment_type")
    refute metadata.key?("object_type"), "object_type is added by the provider's unwrap, not by the payload"
  end

  test "re-syncing the same payments does not duplicate them" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment ])

    2.times { BunqAccount::Transactions::Processor.new(@bunq_account).process }

    assert_equal 1, account.reload.entries.count
  end

  # The name is what a person reads in the list, and bunq puts the only human text
  # into two halves that are useless apart. These pin the combination rules.
  test "combines the payee and the payment's own text into the name" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [
      payment(description: "Invoice 42", counterparty_name: "Hetzner Online GmbH")
    ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    entry = account.reload.entries.sole
    assert_equal "Hetzner Online GmbH - Invoice 42", entry.name
    assert_nil entry.notes
  end

  test "uses the payee alone when the payment carries no text of its own" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [ payment(description: "") ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal "ALBERT HEIJN", account.reload.entries.sole.name
  end

  test "uses the payment's own text when there is no counterparty" do
    account = link
    payload = payment(description: "ATM withdrawal")
    payload["counterparty_alias"] = nil
    @bunq_account.update!(raw_transactions_payload: [ payload ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal "ATM withdrawal", account.reload.entries.sole.name
  end

  test "does not repeat a payee that is the payment's own text" do
    account = link
    @bunq_account.update!(raw_transactions_payload: [
      payment(description: "ALBERT HEIJN", counterparty_name: "ALBERT HEIJN")
    ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal "ALBERT HEIJN", account.reload.entries.sole.name
  end

  # A move between the connection's own accounts carries no description, and bunq
  # names the counterparty after the holder — dropping that name too left the row
  # called "Transaction", which says nothing about a 1.00 EUR savings move.
  test "names a nameless move between its own accounts after the holder" do
    @bunq_account.update!(account_number: "NL00BUNQ0000000001")
    account = link
    @bunq_account.update!(raw_transactions_payload: [
      payment(
        description: "",
        counterparty_name: "B.O. Lorenzen",
        counterparty_iban: "NL00BUNQ0000000001"
      )
    ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal "B.O. Lorenzen", account.reload.entries.sole.name
  end

  test "falls back to a generic name when bunq sends nothing to name it by" do
    account = link
    payload = payment(description: "")
    payload["counterparty_alias"] = nil
    @bunq_account.update!(raw_transactions_payload: [ payload ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    assert_equal "Transaction", account.reload.entries.sole.name
  end

  test "cuts the description to fit the name and keeps the full text in the notes" do
    account = link
    description = "Kundennummer: K0800590005 " + ("Rechnungsnummer 082001329258 " * 20).strip
    @bunq_account.update!(raw_transactions_payload: [
      payment(description: description, counterparty_name: "Hetzner Online GmbH")
    ])

    BunqAccount::Transactions::Processor.new(@bunq_account).process

    entry = account.reload.entries.sole
    assert_operator entry.name.length, :<=, BunqAccount::Transactions::Processor::NAME_LIMIT
    assert entry.name.start_with?("Hetzner Online GmbH - "), "the payee is never cut"
    assert entry.name.end_with?("…")
    assert_equal description, entry.notes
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

    def payment(id: 26_174_613, value: "-12.50", currency: "EUR", description: "Groceries",
                counterparty_name: "ALBERT HEIJN", counterparty_iban: "NL00INGB0000000000",
                is_light: false, label_user: nil)
      alias_payload = {
        "iban" => counterparty_iban,
        "display_name" => counterparty_name,
        "is_light" => is_light
      }
      alias_payload["label_user"] = label_user if label_user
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
        "counterparty_alias" => alias_payload,
        "balance_after_mutation" => { "value" => "1487.75", "currency" => "EUR" }
      }
    end
end
