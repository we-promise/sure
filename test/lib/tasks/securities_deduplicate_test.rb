# frozen_string_literal: true

require "test_helper"
require "rake"

RakeTaskTestHelper.load_task("securities:deduplicate", "securities")

class SecuritiesDeduplicateTest < ActiveSupport::TestCase
  setup do
    RakeTaskTestHelper.prepare("securities:deduplicate")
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

  [ "false", "0", "FALSE", " 0 ", "no", "n" ].each do |arg|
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

  [ "true", "1", "yes", "maybe" ].each do |arg|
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
end
