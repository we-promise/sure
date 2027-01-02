require "test_helper"

class Security::MergerTest < ActiveSupport::TestCase
  include EntriesTestHelper, ActiveJob::TestHelper

  setup do
    @account = accounts(:investment)
    @placeholder = Security.create!(ticker: "MRGX", offline: true, offline_reason: "resolution_pending")
    @listed = Security.create!(ticker: "MRGX", exchange_operating_mic: "XNAS", name: "Merge Co")
  end

  test "moves holdings, trades, prices, splits and tags onto the target and deletes the source" do
    only_on_placeholder = create_holding(@placeholder, date: 3.days.ago.to_date, qty: 2)
    newer_on_placeholder = create_holding(@placeholder, date: 2.days.ago.to_date, qty: 5)
    older_on_listed = create_holding(@listed, date: 2.days.ago.to_date, qty: 3)
    older_on_placeholder = create_holding(@placeholder, date: 1.day.ago.to_date, qty: 7)
    newer_on_listed = create_holding(@listed, date: 1.day.ago.to_date, qty: 4)
    older_on_listed.update_columns(updated_at: 1.hour.ago)
    older_on_placeholder.update_columns(updated_at: 1.hour.ago)

    trade_entry = create_trade(@placeholder, account: @account, qty: 1, date: 3.days.ago.to_date, price: 10)

    moved_price = Security::Price.create!(security: @placeholder, date: 3.days.ago.to_date, price: 10, currency: "USD")
    Security::Price.create!(security: @placeholder, date: 2.days.ago.to_date, price: 11, currency: "USD")
    kept_price = Security::Price.create!(security: @listed, date: 2.days.ago.to_date, price: 12, currency: "USD")

    moved_split = Security::Split.create!(security: @placeholder, ex_date: 10.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")
    Security::Split.create!(security: @placeholder, ex_date: 20.days.ago.to_date, numerator: 3, denominator: 1, source: "manual")
    kept_split = Security::Split.create!(security: @listed, ex_date: 20.days.ago.to_date, numerator: 4, denominator: 1, source: "manual")

    Tagging.create!(tag: tags(:one), taggable: @placeholder)
    Tagging.create!(tag: tags(:one), taggable: @listed)
    Tagging.create!(tag: tags(:two), taggable: @placeholder)

    Account.any_instance.expects(:sync_later).once

    assert_equal @listed, Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_not Security.exists?(@placeholder.id)

    assert_equal @listed.id, only_on_placeholder.reload.security_id
    assert_equal @listed.id, newer_on_placeholder.reload.security_id
    assert_not Holding.exists?(older_on_listed.id)
    assert_not Holding.exists?(older_on_placeholder.id)
    assert_equal @listed.id, newer_on_listed.reload.security_id
    assert_equal [ 2, 5, 4 ], @account.holdings.where(security: @listed).order(:date).pluck(:qty).map(&:to_i)

    assert_equal @listed.id, trade_entry.reload.trade.security_id

    assert_equal [ moved_price.id, kept_price.id ].sort, @listed.prices.ids.sort
    assert_equal [ moved_split.id, kept_split.id ].sort, @listed.splits.ids.sort
    assert_equal [ tags(:one).id, tags(:two).id ].sort, Tagging.where(taggable: @listed).pluck(:tag_id).sort
  end

  # The target's own rows were materialized from its trades alone. The
  # source's trades now count too and can close the position a transfer
  # left unknown, so the mark goes until the account's sync works it out.
  test "the trades moved onto the target clear its rows' unknown-cost marks in the accounts they reach" do
    kept = create_holding(@listed, date: 1.day.ago.to_date, qty: 1)
    kept.update_columns(cost_basis_unknown: true)
    elsewhere = accounts(:crypto).holdings.create!(security: @listed, date: 1.day.ago.to_date, qty: 1, price: 10, amount: 10,
                                                   currency: "USD", cost_basis_unknown: true)
    create_trade(@placeholder, account: @account, qty: -1, date: 2.days.ago.to_date, price: 10)
    updated_at = kept.reload.updated_at

    Security::Merger.new(from: @placeholder, into: @listed).merge!(sync: false)

    assert_not kept.reload.cost_basis_unknown?
    assert_equal updated_at, kept.updated_at, "a cleared mark is no new write: updated_at decides collisions"
    assert elsewhere.reload.cost_basis_unknown?, "an account the merge never reached keeps its mark"
  end

  test "repoints provider securities and drops remaps onto the security itself" do
    other = Security.create!(ticker: "MRGY", exchange_operating_mic: "XNAS")
    remapped_to_listed = create_holding(@listed, date: Date.current, qty: 1, provider_security: @placeholder, security_locked: true)
    remapped_elsewhere = create_holding(other, date: Date.current, qty: 1, provider_security: @placeholder, security_locked: true)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    remapped_to_listed.reload
    assert_nil remapped_to_listed.provider_security_id
    assert_not remapped_to_listed.security_locked

    remapped_elsewhere.reload
    assert_equal @listed.id, remapped_elsewhere.provider_security_id
    assert remapped_elsewhere.security_locked
  end

  test "combines opening lots and repoints lot origins" do
    HoldingLot.create!(account: @account, security: @placeholder, origin_security: @placeholder, qty: 2, currency: "USD")
    listed_lot = HoldingLot.create!(account: @account, security: @listed, origin_security: @listed, qty: 3, currency: "USD")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    lots = HoldingLot.where(account: @account, security: @listed)
    assert_equal [ listed_lot.id ], lots.ids
    assert_equal 5, listed_lot.reload.qty
    assert_not HoldingLot.where(origin_security_id: @placeholder.id).exists?
  end

  test "leaves both rows alone when the condition no longer holds under the lock" do
    @placeholder.update!(offline: false, offline_reason: nil)

    Security::Merger.new(from: @placeholder, into: @listed).merge!(condition: ->(source) { source.offline? })

    assert Security.exists?(@placeholder.id)
  end

  test "is a no-op when the source is the target" do
    Account.any_instance.expects(:sync_later).never

    assert_equal @listed, Security::Merger.new(from: @listed, into: @listed).merge!
    assert Security.exists?(@listed.id)
  end

  test "returns the target when the source was already merged" do
    stale = Security.find(@placeholder.id)
    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal @listed, Security::Merger.new(from: stale, into: @listed).merge!
  end

  test "a merge keeps the source's manual split over the target's provider split, and logs the dropped terms" do
    ex_date = 10.days.ago.to_date
    manual = Security::Split.create!(security: @placeholder, ex_date: ex_date, numerator: 2, denominator: 1, source: "manual")
    provided = Security::Split.create!(security: @listed, ex_date: ex_date, numerator: 3, denominator: 1, source: "snaptrade")

    assert_difference -> { DebugLogEntry.where(category: "security_split").count }, 1 do
      Security::Merger.new(from: @placeholder, into: @listed).merge!
    end

    assert_equal [ [ manual.id, "manual", 2 ] ], @listed.splits.reload.map { |split| [ split.id, split.source, split.numerator ] }
    assert_not Security::Split.exists?(provided.id)
  end

  # A row written before the sources were listed, or by hand, still belongs
  # to the instrument, so it moves rather than rolling the merge back.
  test "a split whose source is not listed still moves onto the target" do
    split = Security::Split.new(security: @placeholder, ex_date: 10.days.ago.to_date, numerator: 2, denominator: 1, source: "yahoo")
    split.save!(validate: false)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_not Security.exists?(@placeholder.id)
    assert_equal [ split.id ], @listed.splits.ids
  end

  # A split changes the share count of every account holding the target, not
  # only of the accounts that referenced the source.
  test "a split moved onto the target rebuilds an account that only held the target" do
    other = families(:empty).accounts.create!(name: "Target only", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    other.holdings.create!(security: @listed, date: 1.day.ago.to_date, qty: 5, price: 10, amount: 50, currency: "USD")
    Security::Split.create!(security: @placeholder, ex_date: 10.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")

    assert_enqueued_with(job: SecuritySplitRematerializeJob, args: [ other, @listed ]) do
      Security::Merger.new(from: @placeholder, into: @listed).merge!
    end
  end

  test "counts what it moved and can leave the syncs to its caller" do
    create_holding(@placeholder, date: 2.days.ago.to_date, qty: 1)
    collided = create_holding(@placeholder, date: 1.day.ago.to_date, qty: 1)
    create_holding(@listed, date: 1.day.ago.to_date, qty: 2).update_columns(updated_at: 1.hour.ago)
    create_trade(@placeholder, account: @account, qty: 1, date: 3.days.ago.to_date, price: 10)
    HoldingLot.create!(account: @account, security: @placeholder, qty: 2, currency: "USD")
    other = Security.create!(ticker: "MRGO", exchange_operating_mic: "XNAS")
    HoldingLot.create!(account: @account, security: other, origin_security: @placeholder, qty: 1, currency: "USD")
    Account.any_instance.expects(:sync_later).never

    merger = Security::Merger.new(from: @placeholder, into: @listed)
    merger.merge!(sync: false)

    assert_equal({ holdings_moved: 2, holdings_removed: 1, trades: 1, lots: 1, references: 1 }, merger.counts)
    assert_equal [ @account.id ], merger.account_ids
    assert_equal @listed.id, collided.reload.security_id
  end

  # Another row of the same ticker and MIC still exists while a group is
  # merged, so the keeper's name is written without re-validating the ticker.
  test "a keeper with no name takes the duplicate's while another duplicate remains" do
    ActiveRecord::Base.connection.execute("DROP INDEX index_securities_on_ticker_and_exchange_operating_mic_unique")
    keeper = Security.new(ticker: "MRGZ", exchange_operating_mic: "XNAS").tap { |s| s.save!(validate: false) }
    named = Security.new(ticker: "MRGZ", exchange_operating_mic: "XNAS", name: "Merge Z").tap { |s| s.save!(validate: false) }
    Security.new(ticker: "mrgz", exchange_operating_mic: "XNAS").save!(validate: false)

    Security::Merger.new(from: named, into: keeper).merge!

    assert_not Security.exists?(named.id)
    assert_equal "Merge Z", keeper.reload.name
  end

  test "a group merges whole or not at all, and leaves the syncs to its caller" do
    second = Security.create!(ticker: "MRGX", exchange_operating_mic: "XNYS")
    first_holding = create_holding(@placeholder, date: 1.day.ago.to_date, qty: 1)
    create_holding(second, date: 2.days.ago.to_date, qty: 1)
    account_ids = Set.new

    Account.any_instance.expects(:sync_later).never
    counts = Security::Merger.merge_group!([ @placeholder, second ], into: @listed, account_ids: account_ids)
    assert_equal 2, counts[:holdings_moved]
    assert_equal Set[@account.id], account_ids

    third = Security.create!(ticker: "MRGW", offline: true)
    fourth = Security.create!(ticker: "MRGV", offline: true)
    third_holding = create_holding(third, date: 2.days.ago.to_date, qty: 1)
    Security::Merger.any_instance.stubs(:move_taggings!).returns(nil).then.raises(RuntimeError, "boom")

    rolled_back_ids = Set.new

    assert_raises(RuntimeError) { Security::Merger.merge_group!([ third, fourth ], into: @listed, account_ids: rolled_back_ids) }
    assert Security.exists?(third.id), "the first merge is rolled back"
    assert_equal third.id, third_holding.reload.security_id
    assert_equal @listed.id, first_holding.reload.security_id
    assert_empty rolled_back_ids, "a rolled-back group adds no accounts to sync"
  end

  test "a failed sync dispatch is captured in the debug log and the rest still go out" do
    first, second = [ @account, accounts(:depository) ].sort_by(&:id)
    Account.any_instance.expects(:sync_later).twice.raises(RuntimeError, "queue down").then.returns(nil)

    assert_difference -> { DebugLogEntry.count }, 1 do
      Security::Merger.sync_accounts(Set[first.id, second.id])
    end

    entry = DebugLogEntry.recent.first
    assert_equal [ "sync", "error", "Security::Merger" ], [ entry.category, entry.level, entry.source ]
    assert_equal [ first.id, first.family_id ], [ entry.account_id, entry.family_id ]
    assert_equal({ "error_class" => "RuntimeError", "error_message" => "queue down" }, entry.metadata)
  end

  test "a group keeps the most recently written holding when two sources collide" do
    Account.any_instance.stubs(:sync_later)

    [ %i[older newer], %i[newer older] ].each do |order|
      sources = {
        older: Security.create!(ticker: "MRGA", offline: true),
        newer: Security.create!(ticker: "MRGB", offline: true)
      }
      create_holding(sources[:older], date: 1.day.ago.to_date, qty: 1).update_columns(updated_at: 2.days.ago)
      create_holding(sources[:newer], date: 1.day.ago.to_date, qty: 2).update_columns(updated_at: 1.hour.ago)

      Security::Merger.merge_group!(sources.values_at(*order), into: @listed, account_ids: Set.new)

      assert_equal [ 2 ], @account.holdings.where(security: @listed).pluck(:qty).map(&:to_i), "merged #{order.join(' then ')}"
      @account.holdings.where(security: @listed).delete_all
    end
  end

  test "moved and repointed holdings keep their original write time" do
    other = Security.create!(ticker: "MRGY", exchange_operating_mic: "XNAS")
    written_at = 3.days.ago.change(usec: 0)
    moved = create_holding(@placeholder, date: 2.days.ago.to_date, qty: 1)
    remapped_to_listed = create_holding(@listed, date: Date.current, qty: 1, provider_security: @placeholder, security_locked: true)
    remapped_elsewhere = create_holding(other, date: Date.current, qty: 1, provider_security: @placeholder, security_locked: true)
    [ moved, remapped_to_listed, remapped_elsewhere ].each { |holding| holding.update_columns(updated_at: written_at) }

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal @listed.id, moved.reload.security_id
    assert_nil remapped_to_listed.reload.provider_security_id
    assert_equal @listed.id, remapped_elsewhere.reload.provider_security_id
    assert_equal [ written_at ] * 3, [ moved, remapped_to_listed, remapped_elsewhere ].map(&:updated_at)
  end

  test "keeps every family's tags, and one tagging where the target already has the tag" do
    other_tag = families(:empty).tags.create!(name: "Another household's scheme")
    Tagging.create!(tag: tags(:one), taggable: @listed)
    Tagging.create!(tag: tags(:one), taggable: @placeholder)
    Tagging.create!(tag: other_tag, taggable: @placeholder)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ tags(:one).id, other_tag.id ].sort, Tagging.where(taggable: @listed).pluck(:tag_id).sort
    assert_equal [ other_tag ], @listed.tags_for(families(:empty)).to_a
  end

  test "merging a placeholder preserves family proposals and their review times" do
    family = families(:dylan_family)
    other = families(:empty)
    pending = @placeholder.classification_proposals.create!(family: other, region: "europe")
    rejected = @placeholder.classification_proposals.create!(family: family, asset_class: "equity")
    rejected.reject!
    @listed.classification_proposals.create!(family: family, region: "north_america")
    reviewed_at = rejected.updated_at
    proposed_at = pending.updated_at

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ rejected.id, pending.id ].sort, @listed.classification_proposals.pluck(:id).sort
    assert_equal [ "rejected", reviewed_at ], [ rejected.reload.status, rejected.updated_at ]
    assert_equal [ "pending", proposed_at ], [ pending.reload.status, pending.updated_at ]
  end

  test "a proposal already reviewed on the destination wins a collision" do
    family = families(:dylan_family)
    @placeholder.classification_proposals.create!(family: family, region: "europe")
    kept = @listed.classification_proposals.create!(family: family, region: "north_america")
    kept.reject!

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal kept, @listed.classification_proposals.sole
    assert_predicate kept.reload, :rejected?
  end

  test "moves a family's benchmark onto the target" do
    benchmark = families(:dylan_family).benchmarks.create!(security: @placeholder, primary: true)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ @listed.id, true ], benchmark.reload.attributes.values_at("security_id", "primary")
  end

  test "a family benchmarking both keeps the target's row, primary if either was" do
    family = families(:dylan_family)
    other = families(:empty)
    family.benchmarks.create!(security: @placeholder, primary: true)
    kept = family.benchmarks.create!(security: @listed)
    other.benchmarks.create!(security: @placeholder)
    other_kept = other.benchmarks.create!(security: @listed, primary: true)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ kept.id ], family.benchmarks.ids
    assert kept.reload.primary?
    assert_equal [ other_kept.id ], other.benchmarks.ids
    assert other_kept.reload.primary?
  end

  test "a family benchmarking both with neither primary keeps its primary elsewhere" do
    family = families(:dylan_family)
    family.benchmarks.create!(security: @placeholder)
    kept = family.benchmarks.create!(security: @listed)
    primary = family.benchmarks.create!(security: securities(:aapl), primary: true)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ kept.id, primary.id ].sort, family.benchmarks.ids.sort
    assert_not kept.reload.primary?
    assert primary.reload.primary?
  end

  test "moves a family's watchlist item onto the target, one row where it watches both" do
    family = families(:dylan_family)
    other = families(:empty)
    family.watchlist_items.create!(security: @placeholder)
    kept = family.watchlist_items.create!(security: @listed)
    moved = other.watchlist_items.create!(security: @placeholder)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ kept.id ], family.watchlist_items.ids
    assert_equal @listed.id, moved.reload.security_id
  end

  test "moves a stock plan grant onto the target, so it keeps its price" do
    @account.investment.update!(subtype: "stock_plan")
    grant = @account.equity_grants.create!(ticker: "MRGX", security: @placeholder)

    merger = Security::Merger.new(from: @placeholder, into: @listed)
    merger.merge!

    assert_equal @listed.id, grant.reload.security_id
    assert_equal 1, merger.counts[:references]
  end

  test "copies a locked manual classification onto an unlocked target" do
    lock_classification(@placeholder, asset_class: "equity", asset_sub_class: "etf", sector: "Technology", industry: "Software", region: "europe")
    before = classification_of(@listed)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal({ "asset_class" => nil, "asset_sub_class" => nil, "sector" => nil, "industry" => nil, "region" => nil, "classification_source" => nil, "classification_locked" => false }, before)
    assert_equal({ "asset_class" => "equity", "asset_sub_class" => "etf", "sector" => "Technology", "industry" => "Software", "region" => "europe", "classification_source" => "manual", "classification_locked" => true },
      classification_of(@listed))
  end

  test "copies an approved AI classification, unlocked, onto an unclassified target" do
    @placeholder.update!(asset_class: "fixed_income", asset_sub_class: "bond", sector: "Government", classification_source: "ai")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal({ "asset_class" => "fixed_income", "asset_sub_class" => "bond", "sector" => "Government", "industry" => nil, "region" => nil, "classification_source" => "ai", "classification_locked" => false },
      classification_of(@listed))
  end

  test "a copied classification keeps the target's fields the source left blank" do
    @listed.update!(asset_class: "equity", asset_sub_class: "stock", sector: "Financials", industry: "Banks", region: "north_america", classification_source: "ai")
    lock_classification(@placeholder, asset_class: "fixed_income", asset_sub_class: "bond")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal({ "asset_class" => "fixed_income", "asset_sub_class" => "bond", "sector" => "Financials", "industry" => "Banks", "region" => "north_america", "classification_source" => "manual", "classification_locked" => true },
      classification_of(@listed))
  end

  # The rule ClassificationProposal#proposed_attributes applies on approval:
  # a blank sub-class keeps the target's only under the same asset class.
  test "a fund classification clears the region the target's listing implies, and keeps any other" do
    @listed.update!(country_code: "IE")
    listing_region = @listed.reload.region
    assert_not_nil listing_region
    lock_classification(@placeholder, asset_class: "equity", asset_sub_class: "etf")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ "etf", nil ], @listed.reload.attributes.values_at("asset_sub_class", "region")

    other_target = Security.create!(ticker: "MRGF", exchange_operating_mic: "XNAS", country_code: "IE")
    other_target.update_columns(region: "asia_pacific")
    other_source = Security.create!(ticker: "MRGF", offline: true, offline_reason: "resolution_pending")
    lock_classification(other_source, asset_class: "equity", asset_sub_class: "etf")

    Security::Merger.new(from: other_source, into: other_target).merge!

    assert_equal "asia_pacific", other_target.reload.region
  end

  test "a blank source sub-class keeps the target's under the same asset class only" do
    @listed.update!(asset_class: "equity", asset_sub_class: "etf", classification_source: "provider")
    lock_classification(@placeholder, asset_class: "equity")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ "equity", "etf", "manual" ], @listed.reload.attributes.values_at("asset_class", "asset_sub_class", "classification_source")

    @listed.update_columns(asset_class: "fixed_income", asset_sub_class: "bond", classification_source: "provider", classification_locked: false)
    other = Security.create!(ticker: "MRGO", offline: true, offline_reason: "resolution_pending")
    lock_classification(other, asset_class: "equity")

    Security::Merger.new(from: other, into: @listed).merge!

    assert_equal [ "equity", nil ], @listed.reload.attributes.values_at("asset_class", "asset_sub_class")
  end

  test "a manual source outranks an AI target, and nothing else outranks the target" do
    [
      [ "manual", "ai", true ],
      [ "ai", "ai", false ],
      [ "manual", "manual", false ],
      [ "ai", "manual", false ]
    ].each do |source, target, copies|
      @listed.update!(asset_class: "fixed_income", asset_sub_class: "bond", sector: "Government", classification_source: target, classification_locked: false)
      placeholder = Security.create!(ticker: "MRG#{source.upcase}#{target.upcase}", offline: true, offline_reason: "resolution_pending")
      placeholder.update!(asset_class: "equity", asset_sub_class: "stock", sector: "Technology", classification_source: source)
      before = classification_of(@listed)

      Security::Merger.new(from: placeholder, into: @listed).merge!

      expected = copies ? before.merge("asset_class" => "equity", "asset_sub_class" => "stock", "sector" => "Technology", "classification_source" => source) : before
      assert_equal expected, classification_of(@listed), "#{source} source onto #{target} target"
    end
  end

  test "classifies a target that fails validation for an unrelated reason" do
    @listed.update_column(:price_provider, "retired_provider")
    assert_not @listed.reload.valid?
    lock_classification(@placeholder, asset_class: "equity", asset_sub_class: "etf")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_not Security.exists?(@placeholder.id)
    assert_equal [ "equity", "etf", "manual" ], @listed.reload.attributes.values_at("asset_class", "asset_sub_class", "classification_source")
  end

  test "a sector-only source leaves the target's classification untouched" do
    @listed.update!(asset_class: "equity", asset_sub_class: "stock", classification_source: "provider")
    lock_classification(@placeholder, sector: "Energy", industry: "Oil & Gas")
    before = classification_of(@listed)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal before, classification_of(@listed)
  end

  test "a locked target keeps its own classification" do
    @listed.update!(asset_class: "fixed_income", asset_sub_class: "bond", sector: "Government", classification_source: "provider", classification_locked: true)
    lock_classification(@placeholder, asset_class: "equity", asset_sub_class: "stock", sector: "Technology", region: "europe")
    before = classification_of(@listed)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal before, classification_of(@listed)
  end

  test "reads the target's lock under the merge lock, not from a stale target" do
    [
      { classification_source: "provider", classification_locked: true },
      { classification_source: "manual", classification_locked: false }
    ].each_with_index do |concurrent_write, i|
      placeholder = Security.create!(ticker: "MRGS#{i}", offline: true, offline_reason: "resolution_pending")
      lock_classification(placeholder, asset_class: "equity", asset_sub_class: "stock", sector: "Technology")
      @listed.update_columns(sector: nil, classification_source: nil, classification_locked: false)
      stale_target = Security.find(@listed.id)
      @listed.update!(sector: "Government", **concurrent_write)
      before = classification_of(@listed)

      Security::Merger.new(from: placeholder, into: stale_target).merge!

      assert_equal before, classification_of(@listed), concurrent_write.inspect
    end
  end

  test "an unlocked source leaves the target's classification alone" do
    @placeholder.update!(asset_class: "equity", asset_sub_class: "stock", sector: "Technology", classification_source: "provider")
    before = classification_of(@listed)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal before, classification_of(@listed)
  end

  test "moves the source's constituents onto a target that has none" do
    @placeholder.constituents.create!(ticker: "AAA", weight: 60)
    @placeholder.constituents.create!(ticker: "BBB", weight: 40)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ "AAA", "BBB" ], @listed.constituents.order(:ticker).pluck(:ticker)
  end

  test "moved constituents carry the source's fetch stamp" do
    fetched_at = 3.days.ago.change(usec: 0)
    @placeholder.constituents.create!(ticker: "AAA", weight: 100)
    @placeholder.update_columns(constituents_fetched_at: fetched_at, constituents_fetched_from: "eodhd")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ fetched_at, "eodhd" ], @listed.reload.attributes.values_at("constituents_fetched_at", "constituents_fetched_from")
  end

  # An empty answer is not carried over: the target would otherwise read as
  # answered and refuse a later source's rows in the same group.
  test "a source the provider answered with no constituents leaves the target unanswered" do
    @placeholder.update_columns(constituents_fetched_at: 2.days.ago, constituents_fetched_from: "eodhd")

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ nil, nil ], @listed.reload.attributes.values_at("constituents_fetched_at", "constituents_fetched_from")
    assert_empty @listed.constituents
  end

  test "a group takes a later source's constituents after an earlier empty answer" do
    empty = Security.create!(ticker: "MRGE", offline: true, offline_reason: "resolution_pending")
    empty.update_columns(constituents_fetched_at: 2.days.ago, constituents_fetched_from: "eodhd")
    held = Security.create!(ticker: "MRGF", offline: true, offline_reason: "resolution_pending")
    held.constituents.create!(ticker: "AAA", weight: 100)

    Security::Merger.merge_group!([ empty, held ], into: @listed, account_ids: Set.new)

    assert_equal [ "AAA" ], @listed.constituents.pluck(:ticker)
  end

  # Security#store_constituents keeps a set written since an import read the
  # fund only when the replacement time moved; adopted rows are such a set.
  test "adopted constituents advance the target's replacement time" do
    @placeholder.constituents.create!(ticker: "AAA", weight: 100)
    @placeholder.update_columns(constituents_fetched_at: 3.days.ago, constituents_fetched_from: "eodhd")
    assert_nil @listed.constituents_replaced_at

    travel_to Time.zone.local(2026, 12, 12, 9, 0, 0) do
      Security::Merger.new(from: @placeholder, into: @listed).merge!
    end

    assert_equal Time.zone.local(2026, 12, 12, 9, 0, 0), @listed.reload.constituents_replaced_at
  end


  test "a target whose provider reported no constituents keeps none" do
    fetched_at = 1.day.ago.change(usec: 0)
    @listed.update_column(:constituents_fetched_at, fetched_at)
    @placeholder.constituents.create!(ticker: "AAA", weight: 100)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_empty @listed.constituents
    assert_equal fetched_at, @listed.reload.constituents_fetched_at
  end

  test "a target with constituents keeps its own list" do
    @placeholder.constituents.create!(ticker: "AAA", weight: 60)
    @listed.constituents.create!(ticker: "ZZZ", weight: 100)

    Security::Merger.new(from: @placeholder, into: @listed).merge!

    assert_equal [ "ZZZ" ], @listed.constituents.pluck(:ticker)
    assert_not Security::Constituent.where(security_id: @placeholder.id).exists?
  end

  test "a group keeps the first asserted classification and the first constituents" do
    first = Security.create!(ticker: "MRGA", offline: true, offline_reason: "resolution_pending")
    second = Security.create!(ticker: "MRGB", offline: true, offline_reason: "resolution_pending")
    first.update!(asset_class: "equity", asset_sub_class: "stock", sector: "Technology", classification_source: "ai")
    second.update!(asset_class: "fixed_income", asset_sub_class: "bond", sector: "Government", classification_source: "ai")
    first.constituents.create!(ticker: "AAA", weight: 100)
    second.constituents.create!(ticker: "BBB", weight: 100)

    Security::Merger.merge_group!([ first, second ], into: @listed, account_ids: Set.new)

    assert_equal [ "equity", "Technology", "ai" ], @listed.reload.attributes.values_at("asset_class", "sector", "classification_source")
    assert_equal [ "AAA" ], @listed.constituents.pluck(:ticker)
  end

  private
    def lock_classification(security, **attributes)
      security.update!(**attributes, classification_source: "manual", classification_locked: true)
    end

    def classification_of(security)
      security.reload.attributes.slice("asset_class", "asset_sub_class", "sector", "industry", "region", "classification_source", "classification_locked")
    end

    def create_holding(security, date:, qty:, **attributes)
      @account.holdings.create!(security: security, date: date, qty: qty, price: 10, amount: qty * 10, currency: "USD", **attributes)
    end
end
