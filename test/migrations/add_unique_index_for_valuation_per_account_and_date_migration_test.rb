# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261007100000_add_unique_index_for_valuation_per_account_and_date")

# The index build itself runs CONCURRENTLY and can't run inside the test
# transaction, so these cover the duplicate cleanup that runs before it.
class AddUniqueIndexForValuationPerAccountAndDateMigrationTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @date = Date.new(2026, 1, 15)
    ActiveRecord::Base.connection.execute("DROP INDEX IF EXISTS #{AddUniqueIndexForValuationPerAccountAndDate::INDEX_NAME}")
  end

  test "keeps the most recently updated valuation per account and date" do
    older = valuation(amount: 1000, updated_at: 2.days.ago)
    newer = valuation(amount: 1200, updated_at: 1.day.ago)

    assert_difference [ "Entry.count", "Valuation.count" ], -1 do
      remove_duplicates
    end

    assert Entry.exists?(newer.id)
    assert_not Entry.exists?(older.id)
    assert_not Valuation.exists?(older.entryable_id)
  end

  test "leaves single valuations and other dates and accounts alone" do
    other_date = valuation(amount: 900, date: @date - 1)
    other_account = valuation(amount: 800, account: accounts(:credit_card))
    single = valuation(amount: 1000)

    assert_no_difference "Entry.count" do
      remove_duplicates
    end

    assert Entry.exists?(other_date.id)
    assert Entry.exists?(other_account.id)
    assert Entry.exists?(single.id)
  end

  test "can run twice" do
    valuation(amount: 1000, updated_at: 2.days.ago)
    newer = valuation(amount: 1200, updated_at: 1.day.ago)

    remove_duplicates
    assert_no_difference "Entry.count" do
      remove_duplicates
    end

    assert Entry.exists?(newer.id)
  end

  test "keeps an opening anchor and gives it the newer reconciliation's amount" do
    opening = valuation(amount: 1000, kind: "opening_anchor", updated_at: 2.days.ago)
    reconciliation = valuation(amount: 1200, updated_at: 1.day.ago)

    remove_duplicates

    assert_not Entry.exists?(reconciliation.id)
    assert_equal "opening_anchor", opening.reload.entryable.kind
    assert_equal 1200, opening.amount
    assert_equal 1200, Account::OpeningBalanceManager.new(@account.reload).opening_balance
  end

  test "keeps a current anchor over a reconciliation on the same date" do
    reconciliation = valuation(amount: 1200, updated_at: 2.days.ago)
    current = valuation(amount: 1500, kind: "current_anchor", updated_at: 1.day.ago)

    remove_duplicates

    assert_not Entry.exists?(reconciliation.id)
    assert_equal 1500, current.reload.amount
    assert_equal "current_anchor", current.entryable.kind
  end

  test "keeps the opening anchor when both anchors share a date" do
    opening = valuation(amount: 1000, kind: "opening_anchor", updated_at: 2.days.ago)
    current = valuation(amount: 1500, kind: "current_anchor", updated_at: 1.day.ago)

    remove_duplicates

    assert_not Entry.exists?(current.id)
    assert_equal 1500, opening.reload.amount
  end

  test "copies the newer valuation's currency together with its amount" do
    anchor = valuation(amount: 1000, kind: "current_anchor", updated_at: 2.days.ago)
    reconciliation = valuation(amount: 900, currency: "EUR", updated_at: 1.day.ago)

    remove_duplicates

    assert_not Entry.exists?(reconciliation.id)
    anchor.reload
    assert_equal 900, anchor.amount
    assert_equal "EUR", anchor.currency
  end

  test "keeps a valuation that moved off the duplicate date after it was ranked" do
    older = valuation(amount: 1000, updated_at: 2.days.ago)
    newer = valuation(amount: 1200, updated_at: 1.day.ago)
    moved_to = @date - 10

    migration = AddUniqueIndexForValuationPerAccountAndDate.new
    ranking_query = migration.method(:select_all)
    migration.define_singleton_method(:select_all) do |*args, **kwargs|
      ranking_query.call(*args, **kwargs).tap { Entry.where(id: older.id).update_all(date: moved_to) }
    end

    assert_no_difference [ "Entry.count", "Valuation.count" ] do
      ActiveRecord::Migration.suppress_messages { migration.send(:remove_duplicate_valuations) }
    end

    assert_equal moved_to, older.reload.date
    assert Entry.exists?(newer.id)
  end

  test "ranks an entry whose valuation row is missing, so no duplicate is left" do
    orphan = valuation(amount: 1000, updated_at: 2.days.ago)
    Valuation.where(id: orphan.entryable_id).delete_all
    kept = valuation(amount: 1200, updated_at: 1.day.ago)

    remove_duplicates

    assert_not Entry.exists?(orphan.id)
    assert Entry.exists?(kept.id)
    assert_empty ActiveRecord::Base.connection.select_rows(AddUniqueIndexForValuationPerAccountAndDate::DUPLICATE_GROUPS_SQL)
  end

  test "only counts the index when it is on the entries table" do
    connection = ActiveRecord::Base.connection
    migration = AddUniqueIndexForValuationPerAccountAndDate.new
    index_name = AddUniqueIndexForValuationPerAccountAndDate::INDEX_NAME

    connection.execute("CREATE INDEX #{index_name} ON accounts (id)")
    assert_not index_found?(migration)

    connection.execute("DROP INDEX #{index_name}")
    connection.execute(<<~SQL)
      CREATE UNIQUE INDEX #{index_name} ON entries (account_id, date) WHERE entryable_type = 'Valuation'
    SQL
    assert index_found?(migration)
  end

  private
    def index_found?(migration)
      ActiveRecord::Migration.suppress_messages { migration.send(:valid_index_exists?) }
    end

    def remove_duplicates
      # verbose= is process-wide; suppress_messages leaves it as it was.
      ActiveRecord::Migration.suppress_messages do
        AddUniqueIndexForValuationPerAccountAndDate.new.send(:remove_duplicate_valuations)
      end
    end

    # Entry validates one valuation per account and date, so the duplicate
    # the race leaves behind is written past validations.
    def valuation(amount:, date: @date, account: @account, kind: "reconciliation", currency: account.currency, updated_at: Time.current)
      entry = account.entries.new(
        name: "Manual value update", amount: amount, currency: currency, date: date,
        entryable: Valuation.new(kind: kind)
      )
      entry.save!(validate: false)
      entry.update_columns(updated_at: updated_at)
      entry
    end
end
