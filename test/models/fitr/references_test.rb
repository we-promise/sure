require "test_helper"

class Fitr::ReferencesTest < ActiveSupport::TestCase
  ENTRY = {
    "region" => "PS",
    "hijri_year" => 1448,
    "food_type" => "Rice",
    "quantity_per_person" => 2.5,
    "unit" => "kg",
    "cash_permitted" => false,
    "source_url" => "https://www.islamweb.net/en/fatwa/1",
    "reference_on" => "2026-12-01",
    "supports" => "Test entry"
  }.freeze

  test "the references file loads and starts empty" do
    assert_empty Fitr::References.load.all
  end

  test "an empty file is fine" do
    Tempfile.create([ "references", ".yml" ]) do |file|
      assert_empty Fitr::References.load(file.path).all
    end
  end

  test "loads a valid entry" do
    entry = references("ps-1448" => ENTRY).find("ps-1448")

    assert_equal [ "PS", 1448, BigDecimal("2.5"), "kg", false, Date.new(2026, 12, 1) ],
                 [ entry.region, entry.hijri_year, entry.quantity_per_person, entry.unit, entry.cash_permitted, entry.reference_on ]
    assert entry.food?
    assert_not entry.cash?
  end

  test "sources must be islamweb.net pages" do
    [
      "https://example.com/fatwa/1",
      "https://islamweb.net.example.com/fatwa/1",
      "https://notislamweb.net/fatwa/1",
      "http://www.islamweb.net/en/fatwa/1",
      "not a url"
    ].each do |url|
      error = assert_raises(Fitr::References::InvalidError, url) { references("bad" => ENTRY.merge("source_url" => url)) }
      assert_match "islamweb.net", error.message
    end

    assert references("ok" => ENTRY.merge("source_url" => "https://islamweb.net/ar/fatwa/1")).find("ok")
  end

  test "rejects incomplete or invalid entries" do
    [
      ENTRY.except("supports"),
      ENTRY.merge("supports" => " "),
      ENTRY.merge("unit" => "lb"),
      ENTRY.merge("quantity_per_person" => 0),
      ENTRY.merge("quantity_per_person" => nil, "unit" => nil),
      ENTRY.merge("cash_per_person" => 10),
      ENTRY.merge("region" => "ZZ"),
      ENTRY.merge("cash_permitted" => "yes"),
      ENTRY.merge("extra" => "value")
    ].each do |attributes|
      assert_raises(Fitr::References::InvalidError, attributes.inspect) { references("bad" => attributes) }
    end
  end

  test "offers only the region's entries for the year" do
    refs = references(
      "ps-1448" => ENTRY,
      "jo-1448" => ENTRY.merge("region" => "JO"),
      "ps-1447" => ENTRY.merge("hijri_year" => 1447)
    )

    assert_equal [ "ps-1448" ], refs.for(region: "PS", hijri_year: 1448).map(&:key)
    assert_equal [ "ps-1448", "ps-1447" ], refs.for_region("PS").map(&:key)
  end

  private
    def references(entries)
      Fitr::References.new("references" => entries)
    end
end
