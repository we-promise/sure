# frozen_string_literal: true

require "test_helper"
require "rake"

RakeTaskTestHelper.load_task("securities:deduplicate", "securities")
RakeTaskTestHelper.load_task("securities:backfill_warsaw_price_currency", "securities")

class SecuritiesDeduplicateTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    RakeTaskTestHelper.prepare("securities:deduplicate", "securities:backfill_warsaw_price_currency")
    @original_dry_run_env = ENV["DRY_RUN"]
    ENV.delete("DRY_RUN")
    @account = accounts(:investment)
    @canonical = Security.create!(ticker: "DUPX", exchange_operating_mic: "XNAS", name: "Dup X")
    @duplicate = Security.create!(ticker: "DUPX", exchange_operating_mic: nil, name: "Dup X without MIC")
  end

  teardown do
    if @original_dry_run_env.nil?
      ENV.delete("DRY_RUN")
    else
      ENV["DRY_RUN"] = @original_dry_run_env
    end
  end

  # A family's tags on a duplicate are moved like its holdings, trades and
  # prices, rather than destroyed with it.
  test "merging a duplicate without a MIC keeps its tags on the canonical security" do
    canonical = securities(:aapl)
    duplicate = Security.create!(ticker: "AAPL", exchange_operating_mic: nil, name: "Apple duplicate")
    duplicate.taggings.create!(tag: tags(:one))

    capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_not Security.exists?(duplicate.id)
    assert_equal [ tags(:one) ], canonical.tags_for(families(:dylan_family)).to_a
  end

  test "a dry run reports the taggings it would move and changes nothing" do
    duplicate = Security.create!(ticker: "AAPL", exchange_operating_mic: nil, name: "Apple duplicate")
    duplicate.taggings.create!(tag: tags(:one))

    output, = capture_io { Rake::Task["securities:deduplicate"].invoke("true") }

    assert_match(/- 1 taggings/, output)
    assert Security.exists?(duplicate.id)
    assert_equal 1, duplicate.taggings.count
  end

  # A tag the canonical security already carries is not moved (the duplicate's
  # row is destroyed with it), so the report leaves it out.
  test "a dry run counts only the taggings the merge would move" do
    canonical = securities(:aapl)
    canonical.taggings.create!(tag: tags(:one))
    duplicate = Security.create!(ticker: "AAPL", exchange_operating_mic: nil, name: "Apple duplicate")
    duplicate.taggings.create!(tag: tags(:one))
    duplicate.taggings.create!(tag: tags(:two))

    output, = capture_io { Rake::Task["securities:deduplicate"].invoke("true") }

    assert_match(/- 1 taggings/, output)
    assert_no_match(/- 2 taggings/, output)
  end

  test "a duplicate's lots move to the canonical security, and other lots' origin with them" do
    buy = create_trade(@duplicate, account: @account, qty: 2, date: 3.days.ago.to_date, price: 10)
    derived = HoldingLot.create!(account: @account, security: @duplicate, source_entry: buy, qty: 2, unit_cost: 10, currency: "USD", acquired_on: 3.days.ago.to_date)
    HoldingLot.create!(account: @account, security: @duplicate, qty: 4, currency: "USD")
    canonical_opening = HoldingLot.create!(account: @account, security: @canonical, qty: 6, currency: "USD")
    other = Security.create!(ticker: "REMAPPED", name: "Remapped")
    remapped = HoldingLot.create!(account: @account, security: other, origin_security: @duplicate, qty: 1, currency: "USD")

    capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_equal @canonical.id, derived.reload.security_id, "the derived lot keeps its row"
    assert_equal [ [ canonical_opening.id, 10 ] ], HoldingLot.opening.where(account: @account, security: @canonical).pluck(:id, :qty)
    assert_equal @canonical.id, remapped.reload.origin_security_id
  end

  test "a colliding holding keeps the more recently written row" do
    date = Date.current
    Holding.create!(account: @account, security: @canonical, date: date, qty: 1, price: 10, amount: 10, currency: "USD")
    newer = travel_to(1.minute.from_now) { Holding.create!(account: @account, security: @duplicate, date: date, qty: 3, price: 10, amount: 30, currency: "USD") }

    capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_not Security.exists?(@duplicate.id)
    assert_equal [ [ newer.id, 3 ] ], Holding.where(account: @account, security: @canonical, date: date).pluck(:id, :qty)
  end

  test "the accounts that held the duplicate are queued for sync" do
    Holding.create!(account: @account, security: @duplicate, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    assert_difference -> { @account.syncs.count }, 1 do
      capture_io { Rake::Task["securities:deduplicate"].invoke }
    end
  end

  # A sync queued between merges can be absorbed by one already running
  # before the later merges land, so each account is synced once, at the end.
  test "an account touched by two merges is synced once, after both" do
    other_canonical = Security.create!(ticker: "DUPZ", exchange_operating_mic: "XNAS", name: "Dup Z")
    other_duplicate = Security.create!(ticker: "DUPZ", exchange_operating_mic: nil, name: "Dup Z without MIC")
    Holding.create!(account: @account, security: @duplicate, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    Holding.create!(account: @account, security: other_duplicate, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    duplicate_ids = [ @duplicate.id, other_duplicate.id ]

    Account.any_instance.expects(:sync_later).once.with { Security.where(id: duplicate_ids).none? }

    capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_equal 1, Holding.where(account: @account, security: other_canonical).count
  end

  test "a sync dispatch that fails for one account still syncs the others" do
    other_account = accounts(:depository)
    Holding.create!(account: @account, security: @duplicate, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    Holding.create!(account: other_account, security: @duplicate, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    Account.any_instance.expects(:sync_later).twice.raises(StandardError, "queue down").then.returns(nil)
    Rails.logger.expects(:error).with(regexp_matches(/queue down/)).once

    capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_not Security.exists?(@duplicate.id)
  end

  # The per-group rescue does not catch an Interrupt, so the task stops; the
  # merge that committed before it still gets its sync.
  test "a task stopped partway still syncs the accounts its committed merges touched" do
    other_account = accounts(:depository)
    Security.create!(ticker: "DUPZ", exchange_operating_mic: "XNAS", name: "Dup Z")
    other_duplicate = Security.create!(ticker: "DUPZ", exchange_operating_mic: nil, name: "Dup Z without MIC")
    Holding.create!(account: @account, security: @duplicate, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    Holding.create!(account: other_account, security: other_duplicate, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    Security::Merger.any_instance.stubs(:move_taggings!).returns(nil).then.raises(Interrupt)
    synced = nil
    Security::Merger.expects(:sync_accounts).once.with { |ids| synced = ids.to_a; true }

    assert_raises(Interrupt) { capture_io { Rake::Task["securities:deduplicate"].invoke } }

    merged = { @account => @duplicate, other_account => other_duplicate }.reject { |_, duplicate| Security.exists?(duplicate.id) }
    assert_equal 1, merged.size, "one merge committed before the interrupt"
    assert_equal [ merged.keys.first.id ], synced
  end

  test "a dry run changes nothing and reports the lots and references it would move" do
    HoldingLot.create!(account: @account, security: @duplicate, qty: 4, currency: "USD")
    other = Security.create!(ticker: "REFX", name: "Referencing")
    HoldingLot.create!(account: @account, security: other, origin_security: @duplicate, qty: 1, currency: "USD")
    Holding.create!(account: @account, security: other, provider_security: @duplicate, security_locked: true, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    out, = capture_io { Rake::Task["securities:deduplicate"].invoke("true") }

    assert Security.exists?(@duplicate.id)
    assert_equal 1, HoldingLot.where(security: @duplicate).count
    assert_match(/- 1 lots\n    - 2 references/, out)
  end

  test "the task reports what it moved and the rule for colliding holdings" do
    date = Date.current
    Holding.create!(account: @account, security: @canonical, date: date, qty: 1, price: 10, amount: 10, currency: "USD").update_columns(updated_at: 1.hour.ago)
    Holding.create!(account: @account, security: @duplicate, date: date, qty: 3, price: 10, amount: 30, currency: "USD")
    Holding.create!(account: @account, security: @duplicate, date: date - 1.day, qty: 3, price: 10, amount: 30, currency: "USD")

    out, = capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_match "2 holdings moved, 1 colliding holdings removed (the more recently written row is kept)", out
  end

  test "a keeper with no name takes a same-ticker duplicate's" do
    ActiveRecord::Base.connection.execute("DROP INDEX index_securities_on_ticker_and_exchange_operating_mic_unique")
    @duplicate.destroy!
    @canonical.update_columns(name: nil)
    twin = travel_to(1.minute.from_now) { Security.new(ticker: "DUPX", exchange_operating_mic: "XNAS", name: "Dup X named").tap { |s| s.save!(validate: false) } }

    capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_not Security.exists?(twin.id)
    assert_equal "Dup X named", @canonical.reload.name
  end

  # Two rows with the same ticker and MIC cannot be written while the unique
  # index and validation stand; the index is dropped inside the test's
  # transaction and the row saved without validation.
  test "a duplicate with the same ticker and MIC has its lots moved too" do
    ActiveRecord::Base.connection.execute("DROP INDEX index_securities_on_ticker_and_exchange_operating_mic_unique")
    twin = Security.new(ticker: "DUPX", exchange_operating_mic: "XNAS", name: "Dup X twin").tap { |s| s.save!(validate: false) }
    @duplicate.destroy!
    buy = create_trade(twin, account: @account, qty: 2, date: 3.days.ago.to_date, price: 10)
    derived = HoldingLot.create!(account: @account, security: twin, source_entry: buy, qty: 2, unit_cost: 10, currency: "USD", acquired_on: 3.days.ago.to_date)

    capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_not Security.exists?(twin.id)
    assert_equal @canonical.id, derived.reload.security_id
  end

  test "the summary counts every ticker and MIC group, not the last group's duplicates" do
    drop_ticker_mic_index
    duplicate_groups(2, 2, 5)

    out, = capture_io { Rake::Task["securities:deduplicate"].invoke("true") }

    assert_match(/^Found 3 sets of duplicate securities with same ticker \+ MIC$/, out)
    assert_match(/^  Total duplicate sets: 3$/, out)
  end

  test "a live run merges every ticker and MIC group into its first security" do
    drop_ticker_mic_index
    groups = duplicate_groups(2, 2, 5)
    moved = groups.map do |group|
      last = group.last
      trade = create_trade(last, account: @account, qty: 1, date: 2.days.ago.to_date, price: 10)
      holding = Holding.create!(account: @account, security: last, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
      price = Security::Price.create!(security: last, date: 2.days.ago.to_date, price: 10, currency: "USD")
      [ trade.entryable, holding, price ]
    end

    out, = capture_io { Rake::Task["securities:deduplicate"].invoke }

    assert_match(/^Summary:\n  Total duplicate sets: 3\n  Total affected records:\n    - 3 holdings\n    - 3 trades\n    - 3 prices$/, out)
    groups.zip(moved).each do |group, records|
      assert_equal [ group.first.id ], Security.where(id: group.map(&:id)).pluck(:id)
      records.each { |record| assert_equal group.first.id, record.reload.security_id }
    end
  end

  test "the summary reports no sets when nothing shares a ticker and MIC" do
    out, = capture_io { Rake::Task["securities:deduplicate"].invoke("true") }

    assert_match(/^  Total duplicate sets: 0$/, out)
  end

  [ "", "false", "0", "FALSE", " 0 ", "no", "n" ].each do |arg|
    test "running with dry_run=#{arg.inspect} performs a live merge" do
      canonical = securities(:aapl)
      duplicate = Security.create!(ticker: "AAPL", exchange_operating_mic: nil, name: "Apple duplicate")
      holding = Holding.create!(
        account: accounts(:investment), security: duplicate, date: 2.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD"
      )

      stdout, = capture_io { Rake::Task["securities:deduplicate"].invoke(arg) }

      assert_includes stdout, "Mode: Live run (changes applied)"
      assert_not Security.exists?(duplicate.id)
      assert_equal canonical.id, holding.reload.security_id
    end
  end

  [ "true", "1", "yes", "y", "maybe" ].each do |arg|
    test "running with dry_run=#{arg.inspect} performs a dry run" do
      duplicate = Security.create!(ticker: "AAPL", exchange_operating_mic: nil, name: "Apple duplicate")
      holding = Holding.create!(
        account: accounts(:investment), security: duplicate, date: 2.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD"
      )

      stdout, = capture_io { Rake::Task["securities:deduplicate"].invoke(arg) }

      assert_includes stdout, "(DRY RUN)"
      assert_includes stdout, "Mode: Dry run (no changes made)"
      assert Security.exists?(duplicate.id)
      assert_equal duplicate.id, holding.reload.security_id
    end
  end

  test "backfill_warsaw_price_currency defaults to dry_run true and sync_accounts false" do
    captured = invoke_warsaw_backfill
    assert_equal({ dry_run: true, sync_accounts: false }, captured)
  end

  test "backfill_warsaw_price_currency with empty arg and no env defaults to dry_run true" do
    captured = invoke_warsaw_backfill("")
    assert_equal({ dry_run: true, sync_accounts: false }, captured)
  end

  test "backfill_warsaw_price_currency with empty arg falls back to ENV DRY_RUN" do
    ENV["DRY_RUN"] = "false"
    captured = invoke_warsaw_backfill("")
    assert_equal({ dry_run: false, sync_accounts: true }, captured)
  end

  [ "false", "FALSE", "0", " 0 ", "no", "n", "  No " ].each do |arg|
    test "backfill_warsaw_price_currency with dry_run=#{arg.inspect} runs live with sync_accounts true" do
      captured = invoke_warsaw_backfill(arg)
      assert_equal({ dry_run: false, sync_accounts: true }, captured)
    end
  end

  [ "false", "0", "no", "n", "FALSE", " 0 " ].each do |env_val|
    test "backfill_warsaw_price_currency with ENV DRY_RUN=#{env_val.inspect} runs live with sync_accounts true" do
      ENV["DRY_RUN"] = env_val
      captured = invoke_warsaw_backfill
      assert_equal({ dry_run: false, sync_accounts: true }, captured)
    end
  end

  [ "true", "1", "yes", "y", "  TRUE ", "custom" ].each do |arg|
    test "backfill_warsaw_price_currency with dry_run=#{arg.inspect} runs dry with sync_accounts false" do
      captured = invoke_warsaw_backfill(arg)
      assert_equal({ dry_run: true, sync_accounts: false }, captured)
    end
  end

  private
    def invoke_warsaw_backfill(*args)
      captured = nil
      fake_service = Struct.new(:to_h) do
        def call
          self
        end
      end.new({ ok: true })

      Security::WarsawPriceCurrencyBackfill.stub(:new, ->(**kwargs) {
        captured = kwargs
        fake_service
      }) do
        capture_io { Rake::Task["securities:backfill_warsaw_price_currency"].invoke(*args) }
      end

      captured
    end

    def drop_ticker_mic_index
      ActiveRecord::Base.connection.execute("DROP INDEX index_securities_on_ticker_and_exchange_operating_mic_unique")
    end

    # One group of securities sharing a ticker and MIC per size, each group
    # in creation order, so its first security is the one kept.
    def duplicate_groups(*sizes)
      sizes.each_with_index.map do |size, group|
        size.times.map do |index|
          travel_to((group * 10 + index).minutes.from_now) do
            Security.new(ticker: "GRP#{group}", exchange_operating_mic: "XNYS", name: "Group #{group} #{index}").tap { |s| s.save!(validate: false) }
          end
        end
      end
    end
end
