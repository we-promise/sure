# frozen_string_literal: true

require "test_helper"

class OpenfeedAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  setup do
    @openfeed_account = openfeed_accounts(:everyday)
    @account = accounts(:depository)
    @family = openfeed_items(:one).family
    AccountProvider.create!(account: @account, provider: @openfeed_account)
  end

  test "money out is stored as a positive amount" do
    process(row("out", "amount" => "-12.50"), row("in", "amount" => "25.00"))

    assert_equal BigDecimal("12.5"), entry("out").amount
    assert_equal(-25, entry("in").amount)
  end

  test "stores a transaction in its own currency, or the openfeed account's when it names none" do
    @openfeed_account.update!(currency: "NZD", current_balance: nil)
    assert_equal "USD", @account.currency

    process(row("named", "currency" => "aud"), row("unnamed"), row("unknown", "currency" => "XXX"))

    assert_equal %w[AUD NZD NZD], %w[named unnamed unknown].map { |id| entry(id).currency }
  end

  test "skips a pending transaction" do
    result = process(row("t1", "status" => "PENDING"))

    assert_nil entry("t1")
    assert_equal({ success: true, total: 1, imported: 0, skipped: 1, failed: 0, errors: [] }, result)
  end

  test "treats a transaction with no status as posted" do
    result = process(row("t1").except("status"))

    assert entry("t1")
    assert_equal 1, result[:imported]
  end

  test "dates a transaction by the family's calendar" do
    @family.update!(timezone: "Pacific/Auckland")

    process(undated_row("t1", "executionDateTime" => "2026-03-10T12:00:00Z"))

    assert_equal Date.new(2026, 3, 11), entry("t1").date
  end

  test "skips a transaction with no usable date" do
    result = nil
    assert_difference -> { debug_logs.count }, 1 do
      result = process(undated_row("t1"), undated_row("t2", "postedDateTime" => "not a date"))
    end

    assert_nil entry("t1")
    assert_nil entry("t2")
    assert_equal 2, result[:skipped]
    assert_equal 2, debug_logs.last.metadata["skipped"]
  end

  test "names a transaction by merchant and description" do
    process(
      row("both", "merchantName" => "Woolworths", "description" => "WOOLWORTHS 1234 SYDNEY"),
      row("equal", "merchantName" => "Woolworths", "description" => "Woolworths"),
      row("merchant", "merchantName" => "Woolworths", "description" => ""),
      row("description", "description" => "WOOLWORTHS 1234 SYDNEY"),
      row("type", "transactionType" => "PAYMENT"),
      row("nothing")
    )

    assert_equal "Woolworths - WOOLWORTHS 1234 SYDNEY", entry("both").name
    assert_equal "Woolworths", entry("equal").name
    assert_equal "Woolworths", entry("merchant").name
    assert_equal "WOOLWORTHS 1234 SYDNEY", entry("description").name
    assert_equal "PAYMENT", entry("type").name
    assert_equal I18n.t("transactions.unknown_name"), entry("nothing").name
  end

  test "limits a long name to 255 characters" do
    process(row("t1", "description" => "x" * 300))

    assert_equal 255, entry("t1").name.length
  end

  test "records the merchant" do
    process(row("t1", "merchantName" => "Woolworths"), row("t2", "merchantName" => "WOOLWORTHS"))

    merchant = entry("t1").transaction.merchant
    assert_equal "Woolworths", merchant.name
    assert_equal "openfeed", merchant.source
    assert_equal merchant, entry("t2").transaction.merchant
  end

  test "a merchant that cannot be stored does not stop its transaction" do
    Account::ProviderImportAdapter.any_instance.stubs(:find_or_create_merchant).raises(ActiveRecord::RecordInvalid)

    assert process(row("t1", "merchantName" => "Woolworths"))[:success]

    assert_equal "Woolworths", entry("t1").name
    assert_nil entry("t1").transaction.merchant
  end

  test "keeps openfeed's own fields beside the transaction" do
    process(row("t1", "transactionType" => "PAYMENT", "merchantCategoryCode" => "5411", "reference" => "ref", "billerCode" => ""))

    assert_equal({ "transaction_type" => "PAYMENT", "merchant_category_code" => "5411", "reference" => "ref" },
                 entry("t1").transaction.extra["openfeed"])
    assert_equal "ref", entry("t1").notes
  end

  test "keeps the biller's details beside the transaction" do
    process(row("t1", "billerCode" => "12345", "billerName" => "Power Co", "apcaNumber" => "000001"))

    assert_equal({ "biller_code" => "12345", "biller_name" => "Power Co", "apca_number" => "000001" },
                 entry("t1").transaction.extra["openfeed"])
  end

  test "importing the same transaction twice changes nothing" do
    process(row("t1", "merchantName" => "Woolworths", "reference" => "ref"))

    travel 1.hour do
      assert_no_difference -> { @account.entries.count } do
        assert_no_changes -> { [ entry("t1").updated_at, entry("t1").transaction.updated_at ] } do
          process(row("t1", "merchantName" => "Woolworths", "reference" => "ref"))
        end
      end
    end
  end

  test "skips a transaction without an amount" do
    result = process(row("t1").except("amount"), row("t2", "amount" => "abc"))

    assert_nil entry("t1")
    assert_nil entry("t2")
    assert_equal 2, result[:skipped]
  end

  test "skips a transaction without an id" do
    assert_equal 1, process(row(nil))[:skipped]
  end

  test "an account without stored transactions has nothing to import" do
    assert_no_difference -> { debug_logs.count } do
      assert_equal({ success: true, total: 0, imported: 0, skipped: 0, failed: 0, errors: [] },
                   OpenfeedAccount::Transactions::Processor.new(@openfeed_account).process)
    end
  end

  test "drops stored rows older than the overlap once they are imported" do
    process(*rows_by_age(30, 3, 0))

    assert_equal %w[age3 age0], stored_ids
    assert entry("age30")
    assert entry("age3")
    assert entry("age0")
  end

  test "keeps a row dated exactly at the overlap" do
    process(*rows_by_age(8, 7, 0))

    assert_equal %w[age7 age0], stored_ids
  end

  test "keeps every stored row when one fails to import" do
    rows = rows_by_age(30, 3, 0)
    @account.entries.create!(name: "Taken", date: Date.new(2026, 3, 1), amount: 1, currency: "AUD",
                             source: "openfeed", external_id: "openfeed_age3", entryable: Valuation.new(kind: "reconciliation"))

    result = nil
    assert_difference -> { debug_logs.where(level: "warn").count }, 1 do
      result = process(*rows)
    end

    assert_equal 1, result[:failed]
    assert_equal 2, result[:imported]
    assert_not result[:success]
    assert_equal rows, @openfeed_account.reload.raw_transactions_payload
  end

  test "never drops a row it cannot date" do
    process(undated_row("undated"), *rows_by_age(30, 0))

    assert_equal %w[undated age0], stored_ids
  end

  test "importing again after trimming changes nothing" do
    process(*rows_by_age(30, 3, 0))

    assert_no_difference -> { @account.entries.count } do
      assert_no_changes -> { @openfeed_account.reload.attributes.slice("raw_transactions_payload", "updated_at") } do
        OpenfeedAccount::Transactions::Processor.new(@openfeed_account).process
      end
    end
  end

  private

    def process(*rows)
      @openfeed_account.update!(raw_transactions_payload: rows)
      OpenfeedAccount::Transactions::Processor.new(@openfeed_account).process
    end

    def row(id, attributes = {})
      undated_row(id, { "transactionDate" => "2026-03-09" }.merge(attributes))
    end

    def undated_row(id, attributes = {})
      { "transactionId" => id, "status" => "POSTED", "amount" => "-10.00" }.merge(attributes)
    end

    def rows_by_age(*ages)
      ages.map { |age| row("age#{age}", "transactionDate" => (Date.new(2026, 3, 31) - age).iso8601) }
    end

    def entry(id)
      @account.entries.find_by(external_id: "openfeed_#{id}", source: "openfeed")
    end

    def stored_ids
      @openfeed_account.reload.raw_transactions_payload.pluck("transactionId")
    end

    def debug_logs
      DebugLogEntry.where(provider_key: "openfeed", source: "OpenfeedAccount::Transactions::Processor")
    end
end
