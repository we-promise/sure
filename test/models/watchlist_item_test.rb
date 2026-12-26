require "test_helper"

class WatchlistItemTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @aapl = securities(:aapl)
    @msft = securities(:msft)
  end

  test "a second row for the same family and security is invalid" do
    @family.watchlist_items.create!(security: @aapl)
    duplicate = @family.watchlist_items.build(security: @aapl)

    assert_not duplicate.valid?
    assert duplicate.errors.added?(:security_id, :taken, value: @aapl.id)
  end

  test "the database refuses a second row for the same family and security" do
    @family.watchlist_items.create!(security: @aapl)

    assert_raises(ActiveRecord::RecordNotUnique) do
      WatchlistItem.new(family: @family, security: @aapl).save!(validate: false)
    end
  end

  test "two families can watch the same security" do
    @family.watchlist_items.create!(security: @aapl)

    assert families(:empty).watchlist_items.build(security: @aapl).valid?
  end

  test "another family's watchlist item is not in family.watchlist_items" do
    other = families(:empty).watchlist_items.create!(security: @aapl)
    mine = @family.watchlist_items.create!(security: @msft)

    assert_equal [ mine.id ], @family.watchlist_items.ids
    assert_not_includes @family.watchlist_items.ids, other.id
  end

  test "destroying a security removes its watchlist items in every family and no others" do
    security = Security.create!(ticker: "GONE", name: "Gone")
    mine = @family.watchlist_items.create!(security: security)
    theirs = families(:empty).watchlist_items.create!(security: security)
    kept = @family.watchlist_items.create!(security: @aapl)

    security.destroy!

    assert_empty WatchlistItem.where(id: [ mine.id, theirs.id ])
    assert WatchlistItem.exists?(kept.id)
  end

  test "destroying a family removes its watchlist and leaves the security" do
    family = Family.create!(name: "Watchlist family")
    item = family.watchlist_items.create!(security: @aapl)

    family.destroy!

    assert_not WatchlistItem.exists?(item.id)
    assert Security.exists?(@aapl.id)
  end
end
