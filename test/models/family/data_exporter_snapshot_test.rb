require "test_helper"

# The ndjson export reads the family in one snapshot, so a change committed
# while it runs stays out of the file. The change is committed from another
# connection, which cannot see a fixture transaction's rows, so this class
# runs without transactional tests and removes every row it creates.
class Family::DataExporterSnapshotTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  teardown do
    if @account
      HoldingLot.where(account_id: @account.id).delete_all
      @account.destroy
    end
    @family&.destroy
    @security&.destroy
  end

  test "a trade edited before its batch loads is exported as it was when the export started" do
    create_trades
    edited = false
    trades = Trade.includes(:security, :lot_source_entry, entry: :account)
    Trade.stubs(:includes).with { edited ||= commit_elsewhere { move_later_trade_and_cost_its_lot } }.returns(trades)

    row = exported_trade_rows.fetch(@later.entryable_id)

    assert edited
    assert_equal @later.date.iso8601, row["date"]
    assert_nil row["lot_total_cost"]
  end

  test "a lot cost set after the export started is not exported" do
    create_trades
    edited = false
    derived = HoldingLot.derived
    HoldingLot.stubs(:derived).with { edited ||= commit_elsewhere { move_later_trade_and_cost_its_lot } }.returns(derived)

    row = exported_trade_rows.fetch(@later.entryable_id)

    assert edited
    assert_nil row["lot_total_cost"]
    assert_equal @later.date.iso8601, row["date"]
  end

  test "a trade deleted after the export started is still exported" do
    create_trades
    edited = false
    trades = Trade.includes(:security, :lot_source_entry, entry: :account)
    Trade.stubs(:includes).with { edited ||= commit_elsewhere { delete_later_trade } }.returns(trades)

    rows = exported_trade_rows

    assert edited
    assert_equal [ @earlier.entryable_id, @later.entryable_id ], rows.keys
  end

  test "the export opens a read-only repeatable read transaction before its first read" do
    create_trades
    statements = []
    callback = ->(*, payload) { statements << payload[:sql] unless payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      Family::DataExporter.new(@family).send(:generate_ndjson)
    end

    assert_equal [ "BEGIN ISOLATION LEVEL REPEATABLE READ", "SET TRANSACTION READ ONLY" ], statements.first(2)
    assert_equal "COMMIT", statements.last
  end

  private

    def create_trades
      @family = Family.create!(name: "Snapshot Export", currency: "USD")
      @account = @family.accounts.create!(name: "Snapshot Brokerage", balance: 0, currency: "USD", accountable: Investment.new)
      @security = Security.create!(ticker: "SNAPX", name: "Snapshot Security")
      @earlier, @later = [ 5.days.ago.to_date, 3.days.ago.to_date ].map do |date|
        @account.entries.create!(
          date: date, amount: 100, name: "Buy #{date}", currency: "USD",
          entryable: Trade.new(security: @security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
        )
      end
      @later_lot = HoldingLot.create!(account: @account, security: @security, source_entry: @later, qty: 1, currency: "USD", acquired_on: @later.date)
    end

    # Runs the block on its own connection, committed before the export reads
    # on, and returns true.
    def commit_elsewhere(&block)
      Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }.join
      true
    end

    def move_later_trade_and_cost_its_lot
      Entry.where(id: @later.id).update_all(date: 10.days.ago.to_date)
      HoldingLot.where(id: @later_lot.id).update_all(manual_total_cost: 75)
    end

    def delete_later_trade
      Entry.where(id: @later.id).delete_all
      Trade.where(id: @later.entryable_id).delete_all
    end

    def exported_trade_rows
      exporter = Family::DataExporter.new(@family)
      exporter.stubs(:trade_export_batch_size).returns(1)
      Zip::File.open_buffer(exporter.generate_export) do |zip|
        return zip.read("all.ndjson").split("\n").map { |line| JSON.parse(line) }
          .select { |line| line["type"] == "Trade" }
          .to_h { |line| [ line.dig("data", "id"), line["data"] ] }
      end
    end
end
