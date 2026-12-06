# frozen_string_literal: true

require "test_helper"
require "rake"

RakeTaskTestHelper.load_task("securities:deduplicate", "securities")
RakeTaskTestHelper.load_task("securities:backfill_warsaw_price_currency", "securities")

class SecuritiesDeduplicateTest < ActiveSupport::TestCase
  setup do
    RakeTaskTestHelper.prepare("securities:deduplicate", "securities:backfill_warsaw_price_currency")
    @original_dry_run_env = ENV["DRY_RUN"]
    ENV.delete("DRY_RUN")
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
end
