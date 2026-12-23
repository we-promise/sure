require "test_helper"

class SimplefinItem::MetadataFreshnessTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @item = SimplefinItem.create!(family: @account.family, name: "Synthetic snapshots",
      access_url: "https://example.com/synthetic")
    @item.syncs.create!(status: :completed, completed_at: Time.current)
    @source = @item.simplefin_accounts.create!(account: @account, account_id: "metadata-order",
      name: "Synthetic checking", account_type: "checking", currency: "USD", current_balance: 100,
      raw_transactions_payload: [ row("seed", description: "Seed") ])
    @now = Time.current.change(usec: 0)
  end

  test "an older response cannot erase newer metadata or prevent a later correction" do
    newer = row("known", description: "Newer", memo: "Keep this detail", extra: { check_number: "42" })
    older = row("known", description: "Older", posted: (@now + 1.day).to_i)
    history = row("history", description: "Previously unseen history", posted: (@now - 30.days).to_i)
    travel_to @now

    import_rows([ older, history ]) do
      travel_to @now + 1.minute
      import_rows([ newer ])
      process_rows
      assert_equal "Keep this detail", entry("known").transaction.extra.dig("simplefin", "memo")
    end
    process_rows

    assert_equal newer.deep_stringify_keys, @source.reload.raw_transactions_payload.find { |tx| tx["id"] == "known" }
    assert_equal "Newer", entry("known").name
    assert_equal "Keep this detail", entry("known").transaction.extra.dig("simplefin", "memo")
    assert_equal "Previously unseen history", entry("history").name

    travel_to @now + 2.minutes
    corrected = row("known", description: "Corrected", memo: "Final detail")
    import_rows([ corrected ])
    process_rows
    assert_equal corrected.deep_stringify_keys, @source.reload.raw_transactions_payload.find { |tx| tx["id"] == "known" }
    assert_equal "Corrected", entry("known").name
    assert_equal "Final detail", entry("known").transaction.extra.dig("simplefin", "memo")
    assert_not entry("known").transaction.extra.fetch("simplefin").key?("extra")
  end

  test "a balance only refresh does not make an in flight transaction response stale" do
    travel_to @now
    import_rows([ row("known", description: "Initial") ])
    travel_to @now + 1.minute
    import_rows([ row("known", description: "Corrected after balance refresh") ]) do
      travel_to @now + 2.minutes
      payload = { id: @source.account_id, name: @source.name, currency: "USD", balance: "200" }
      provider = mock
      provider.expects(:get_accounts).returns(accounts: [ payload ])
      SimplefinItem::Importer.new(@item.reload, simplefin_provider: provider).import_balances_only
    end
    process_rows
    assert_equal "Corrected after balance refresh", entry("known").name
    assert_equal BigDecimal("200"), @source.reload.current_balance
  end

  test "a stale rotated id cannot restore an older identity" do
    initial = row("old-id", description: "Same purchase")
    travel_to @now
    import_rows([ initial ])
    process_rows
    original_entry = entry("old-id")
    travel_to @now + 1.minute
    import_rows([ initial ]) do
      travel_to @now + 2.minutes
      import_rows([ initial.merge(id: "new-id") ])
      process_rows
    end
    assert_no_difference -> { @account.entries.count } do
      process_rows
    end
    assert_equal "simplefin_new-id", original_entry.reload.external_id
    assert_equal %w[new-id seed], @source.reload.raw_transactions_payload.pluck("id").sort
    assert_equal [ "new-id" ], @source.transaction_requests.keys
  end

  test "fresh snapshots clear omitted optional metadata without touching unrelated namespaces" do
    travel_to @now
    import_rows([ row("known", description: "With details", memo: "Old memo", extra: { check_number: "42" }) ])
    process_rows
    txn = entry("known").transaction
    txn.update!(extra: txn.extra.merge("unrelated" => { "keep" => true }))
    travel_to @now + 1.minute
    import_rows([ row("known", description: "Without details") ])
    process_rows
    assert_equal({ "description" => "Without details", "pending" => false },
      entry("known").transaction.extra.fetch("simplefin"))
    assert_equal({ "keep" => true }, entry("known").transaction.extra.fetch("unrelated"))
  end

  private
    def row(id, **attributes)
      { id: id, amount: "-10", currency: "USD", posted: Date.current.to_time.to_i }.merge(attributes)
    end

    def import_rows(rows, &before_response)
      payload = { id: @source.account_id, name: @source.name, type: "checking", currency: "USD", balance: "100" }
      provider = Object.new
      provider.define_singleton_method(:get_accounts) do |*_, **options|
        if options[:start_date]
          before_response&.call
          { accounts: [ payload.merge(transactions: rows) ] }
        else
          { accounts: [ payload ] }
        end
      end
      SimplefinItem::Importer.new(@item.reload, simplefin_provider: provider).import
    end

    def process_rows
      @source.reload.raw_transactions_payload.each do |tx|
        SimplefinEntry::Processor.new(tx, simplefin_account: @source).process
      end
    end

    def entry(id)
      @account.entries.find_by!(external_id: "simplefin_#{id}", source: "simplefin")
    end
end
