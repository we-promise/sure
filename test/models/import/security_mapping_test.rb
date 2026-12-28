require "test_helper"

class Import::SecurityMappingTest < ActiveSupport::TestCase
  setup do
    @import = imports(:trade)
    @import.update!(date_format: "%Y-%m-%d")
  end

  test "key_for composes ticker and canonical MIC" do
    assert_equal "AAPL", Import::SecurityMapping.key_for(ticker: " aapl ", exchange_operating_mic: nil)
    assert_equal "AAPL|XNAS", Import::SecurityMapping.key_for(ticker: "aapl", exchange_operating_mic: "xnas")
  end

  test "key_for escapes a pipe in the ticker so it cannot collide with the exchange separator" do
    piped = Import::SecurityMapping.key_for(ticker: "abc|xnas", exchange_operating_mic: nil)

    assert_equal "ABC\\|XNAS", piped
    assert_not_equal Import::SecurityMapping.key_for(ticker: "ABC", exchange_operating_mic: "XNAS"), piped
  end

  test "a label containing a pipe reads back whole, with no exchange" do
    mapping = build_mapping(key: Import::SecurityMapping.key_for(ticker: "VANGUARD | BOND ETF", exchange_operating_mic: nil))

    assert_equal "VANGUARD | BOND ETF", mapping.ticker
    assert_equal "", mapping.exchange_operating_mic
    assert_equal "VANGUARD | BOND ETF", mapping.display_key
  end

  test "a backslash in the ticker survives the round trip" do
    mapping = build_mapping(key: Import::SecurityMapping.key_for(ticker: "A\\B|C", exchange_operating_mic: "XNAS"))

    assert_equal "A\\B|C", mapping.ticker
    assert_equal "XNAS", mapping.exchange_operating_mic
  end

  test "mappables_by_key keeps a piped label apart from the same ticker and exchange" do
    create_row(ticker: "ABC|XNAS")
    create_row(ticker: "ABC", exchange_operating_mic: "XNAS")

    assert_equal 2, Import::SecurityMapping.mappables_by_key(@import).size
  end

  test "values_count counts the rows of a piped label" do
    create_row(ticker: "VANGUARD | BOND ETF")
    create_row(ticker: "VANGUARD | BOND ETF")
    create_row(ticker: "VANGUARD", exchange_operating_mic: "XNAS")

    key = Import::SecurityMapping.key_for(ticker: "VANGUARD | BOND ETF", exchange_operating_mic: nil)

    assert_equal 2, build_mapping(key: key).values_count
  end

  test "create_mappable! does not take part of a piped label as the exchange" do
    key = Import::SecurityMapping.key_for(ticker: "VANGUARD | BOND ETF", exchange_operating_mic: nil)
    mapping = build_mapping(key: key, value: "BND")
    Security.stubs(:providers).returns([])

    resolver = mock
    resolver.expects(:resolve).returns(securities(:aapl))
    Security::Resolver.expects(:new).with("BND", exchange_operating_mic: nil).returns(resolver)

    mapping.create_mappable!
  end

  test "mappables_by_key matches each known ticker to its own listing" do
    create_row(ticker: "aapl ")
    create_row(ticker: "MSFT")
    create_row(ticker: "UNKNOWN LABEL")

    result = Import::SecurityMapping.mappables_by_key(@import)

    assert_equal securities(:aapl), result["AAPL"]
    assert_equal securities(:msft), result["MSFT"]
    assert_nil result["UNKNOWN LABEL"]
  end

  test "mappables_by_key auto-matches a seeded security by ticker and leaves unknown labels unmatched" do
    aapl = securities(:aapl)

    create_row(ticker: "AAPL")
    create_row(ticker: "VANGUARD TOTAL BOND ETF MARKET")

    result = Import::SecurityMapping.mappables_by_key(@import)

    assert_equal aapl, result["AAPL"]
    assert_nil result["VANGUARD TOTAL BOND ETF MARKET"]
  end

  test "mappables_by_key matches the row exchange when a MIC is given" do
    aapl_nasdaq = securities(:aapl) # XNAS
    aapl_other = Security.create!(ticker: "AAPL", exchange_operating_mic: "XLON", name: "Apple LSE")

    create_row(ticker: "AAPL", exchange_operating_mic: "XLON")

    result = Import::SecurityMapping.mappables_by_key(@import)

    assert_equal aapl_other, result["AAPL|XLON"]
    assert_not_equal aapl_nasdaq, result["AAPL|XLON"]
  end

  test "mappables_by_key prefers the canonical exchange code over a legacy alias" do
    # Saving normalizes the code, so the legacy row is written directly.
    Security.create!(ticker: "PKN", exchange_operating_mic: "XLON").update_column(:exchange_operating_mic, "WAR")
    canonical = Security.create!(ticker: "PKN", exchange_operating_mic: "XWAR")
    create_row(ticker: "PKN", exchange_operating_mic: "WAR")

    assert_equal canonical, Import::SecurityMapping.mappables_by_key(@import)["PKN|XWAR"]
  end

  test "mappables_by_key keeps same-ticker-different-MIC rows as distinct mappings" do
    securities(:aapl) # XNAS
    aapl_lse = Security.create!(ticker: "AAPL", exchange_operating_mic: "XLON", name: "Apple LSE")

    create_row(ticker: "AAPL", exchange_operating_mic: "XNAS")
    create_row(ticker: "AAPL", exchange_operating_mic: "XLON")

    result = Import::SecurityMapping.mappables_by_key(@import)

    assert_equal %w[AAPL|XNAS AAPL|XLON].sort, result.keys.sort
    assert_equal securities(:aapl), result["AAPL|XNAS"]
    assert_equal aapl_lse, result["AAPL|XLON"]
  end

  test "mappables_by_key does not auto-pick when MIC is absent and multiple local listings exist" do
    securities(:aapl) # XNAS
    Security.create!(ticker: "AAPL", exchange_operating_mic: "XLON", name: "Apple LSE")

    create_row(ticker: "AAPL") # no MIC

    result = Import::SecurityMapping.mappables_by_key(@import)

    assert_nil result["AAPL"], "ambiguous ticker with no MIC must not auto-pick a listing"
  end

  test "index_for returns mappings keyed by composite key with mappables preloaded" do
    aapl = securities(:aapl)
    build_mapping(key: "AAPL|XNAS", mappable: aapl)

    index = Import::SecurityMapping.index_for(@import)

    assert_equal aapl, index["AAPL|XNAS"].mappable
    assert index["AAPL|XNAS"].association(:mappable).loaded?, "mappable should be preloaded"
  end

  test "index_for lets many rows resolve their security with no extra queries" do
    aapl = securities(:aapl)
    msft = securities(:msft)
    build_mapping(key: "AAPL|XNAS", mappable: aapl)
    build_mapping(key: "MSFT|XNAS", mappable: msft)

    index = Import::SecurityMapping.index_for(@import)

    # One eager load above; resolving each key (and its mappable) is in memory.
    assert_queries_count(0) do
      assert_equal aapl, index["AAPL|XNAS"].mappable
      assert_equal msft, index["MSFT|XNAS"].mappable
    end
  end

  test "values_count counts rows matching the composite key" do
    create_row(ticker: "AAPL", exchange_operating_mic: "XNAS")
    create_row(ticker: "AAPL", exchange_operating_mic: "XNAS")
    create_row(ticker: "AAPL", exchange_operating_mic: "XLON")

    mapping = build_mapping(key: "AAPL|XNAS")

    assert_equal 2, mapping.values_count
  end

  test "values_count counts the rows once for all of an import's mappings" do
    create_row(ticker: "AAPL")
    create_row(ticker: "AAPL")
    create_row(ticker: "MSFT")
    build_mapping(key: "AAPL")
    build_mapping(key: "MSFT")
    build_mapping(key: "UNKNOWN LABEL")

    mappings = Import.find(@import.id).mappings.securities.order(:key).to_a

    # Uncached, so a recount per mapping can't hide behind the query cache.
    Import::Row.uncached do
      assert_queries_count(1) do
        assert_equal [ 2, 1, 0 ], mappings.map(&:values_count)
      end
    end
  end

  test "values_count normalizes ticker case and exchange aliases" do
    create_row(ticker: "aapl ", exchange_operating_mic: "xnas")
    create_row(ticker: "AAPL", exchange_operating_mic: "XNAS")

    assert_equal 2, build_mapping(key: "AAPL|XNAS").values_count
  end

  test "create_mappable! keeps the row's exchange for a ticker typed without one" do
    mapping = build_mapping(key: "ABC|XLON", value: "ABC")
    security = Security.create!(ticker: "ABC", exchange_operating_mic: "XLON", name: "ABC plc")
    Security.create!(ticker: "ABC", exchange_operating_mic: "XNAS", name: "ABC Inc")

    mapping.create_mappable!

    assert_equal security, mapping.reload.mappable
  end

  test "create_mappable! lets a selected exchange override the row's" do
    mapping = build_mapping(key: "ABC|XLON", value: "ABC|XNAS|")
    Security.create!(ticker: "ABC", exchange_operating_mic: "XLON", name: "ABC plc")
    nasdaq = Security.create!(ticker: "ABC", exchange_operating_mic: "XNAS", name: "ABC Inc")

    mapping.create_mappable!

    assert_equal nasdaq, mapping.reload.mappable
  end

  test "an unresolved descriptive label is invalid so the import cannot be published" do
    mapping = build_mapping(key: "VANGUARD TOTAL BOND ETF MARKET")

    assert_not mapping.valid?
    assert_includes mapping.errors.attribute_names, :mappable
  end

  test "any unresolved mapping is invalid under the hard publish gate" do
    assert_not build_mapping(key: "TSLA").valid?, "a ticker with no mappable must block publishing"
    assert_not build_mapping(key: "VANGUARD TOTAL BOND ETF MARKET").valid?
  end

  test "a mapping with a resolved security is valid" do
    mapping = build_mapping(key: "VANGUARD TOTAL BOND ETF MARKET", mappable: securities(:aapl))

    assert mapping.valid?
  end

  test "mappables_by_key does not auto-match an offline descriptive-label security" do
    Security.create!(ticker: "VANGUARD TOTAL BOND ETF MARKET", offline: true, name: "stale")

    create_row(ticker: "VANGUARD TOTAL BOND ETF MARKET")

    result = Import::SecurityMapping.mappables_by_key(@import)

    assert_nil result["VANGUARD TOTAL BOND ETF MARKET"], "an offline leftover must not auto-match"
  end

  test "mappable_for_sync keeps an existing manual selection over a nil auto-match" do
    bnd = Security.create!(ticker: "BND", exchange_operating_mic: "XNAS", name: "Vanguard Total Bond ETF")
    mapping = build_mapping(key: "VANGUARD TOTAL BOND ETF MARKET", mappable: bnd)

    # A resync (e.g. a row edit) derives no auto-match for a descriptive label.
    assert_equal bnd, mapping.mappable_for_sync(nil), "a manual selection must survive resync"
  end

  test "sync_mappings preserves a manual selection when an unrelated row is edited" do
    bnd = Security.create!(ticker: "BND", exchange_operating_mic: "XNAS", name: "Vanguard Total Bond ETF")
    create_row(ticker: "VANGUARD TOTAL BOND ETF MARKET")
    @import.sync_mappings

    mapping = @import.mappings.securities.find_by(key: "VANGUARD TOTAL BOND ETF MARKET")
    mapping.update!(mappable: bnd)

    # Editing another field triggers a resync.
    @import.sync_mappings

    assert_equal bnd, mapping.reload.mappable, "resync must not wipe the user's mapping"
  end

  test "create_mappable! resolves a combobox value to the existing listing without a provider call" do
    msft = securities(:msft)
    Security.expects(:search_provider).never
    Security::Resolver.expects(:new).never

    mapping = build_mapping(key: "MICROSOFT CORP", value: "MSFT|XNAS|")

    mapping.create_mappable!

    assert_equal msft, mapping.reload.mappable
  end

  test "choosing a listing from one provider leaves the shared security's price provider alone" do
    msft = securities(:msft)
    msft.update!(price_provider: "yahoo_finance")
    mapping = build_mapping(key: "MICROSOFT CORP")

    assert mapping.select!("MSFT|XNAS|twelve_data")

    assert_equal msft, mapping.reload.mappable
    assert_equal "yahoo_finance", msft.reload.price_provider
    assert_equal "MSFT|XNAS|twelve_data", mapping.value
  end

  test "a listing new to the database is created once its provider confirms the exact ticker and exchange" do
    Security.stubs(:providers).returns([ :provider ])
    Security.expects(:search_provider).with("NEWCO", exchange_operating_mic: "XNAS", technical_failure: anything).returns([
      Security.new(ticker: "NEWCOX", exchange_operating_mic: "XNAS", price_provider: "twelve_data"),
      Security.new(ticker: "NEWCO", exchange_operating_mic: "XNAS", price_provider: "yahoo_finance"),
      Security.new(ticker: "NEWCO", exchange_operating_mic: "XNAS", name: "NewCo", country_code: "US", price_provider: "twelve_data")
    ])
    mapping = build_mapping(key: "NEWCO HOLDINGS")

    assert mapping.select!("NEWCO|XNAS|twelve_data")

    security = mapping.reload.mappable
    assert_equal [ "NEWCO", "XNAS", "NewCo", "US", "twelve_data" ],
      [ security.ticker, security.exchange_operating_mic, security.name, security.country_code, security.price_provider ]
    assert_not security.offline?
  end

  test "a selection the provider only matches loosely is left unresolved" do
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "NEWCOX", exchange_operating_mic: "XNAS", price_provider: "twelve_data"),
      Security.new(ticker: "NEWCO", exchange_operating_mic: "XNYS", price_provider: "twelve_data"),
      Security.new(ticker: "NEWCO", exchange_operating_mic: "XNAS", price_provider: "yahoo_finance")
    ])
    mapping = build_mapping(key: "NEWCO HOLDINGS")

    assert_no_difference "Security.count" do
      assert_not mapping.select!("NEWCO|XNAS|twelve_data")
    end

    assert_nil mapping.reload.mappable
    assert_equal "NEWCO|XNAS|twelve_data", mapping.value
    assert_equal [ "NEWCO wasn't found on that exchange, so it wasn't mapped. Choose another result." ], mapping.errors.full_messages
  end

  test "a selection that can't be confirmed because the search failed says so" do
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).with do |_symbol, technical_failure:, **|
      technical_failure.call(:provider)
      true
    end.returns([])
    mapping = build_mapping(key: "NEWCO HOLDINGS")

    assert_no_difference "Security.count" do
      assert_not mapping.select!("NEWCO|XNAS|twelve_data")
    end

    assert_nil mapping.reload.mappable
    assert_equal [ "Couldn't reach the securities provider to confirm NEWCO. Try selecting it again." ], mapping.errors.full_messages
  end

  test "a typed ticker listed on several exchanges waits for the user to choose one" do
    london = Security.create!(ticker: "ABC", exchange_operating_mic: "XLON", name: "ABC plc")
    Security.create!(ticker: "ABC", exchange_operating_mic: "XNAS", name: "ABC Inc")
    Security.stubs(:providers).returns([])
    mapping = build_mapping(key: "ABC HOLDINGS")

    assert_not mapping.select!("abc")
    assert_nil mapping.reload.mappable
    assert_equal "abc", mapping.entered_ticker
    assert_equal [ "ABC is listed on more than one exchange. Choose the exchange to use." ], mapping.errors.full_messages
    assert_equal [ "XLON", "XNAS" ], mapping.exchange_choices.first(2).map(&:last)

    assert mapping.select!("abc", exchange_operating_mic: "XLON")
    assert_equal london, mapping.reload.mappable
    assert_not mapping.awaiting_exchange?
    assert_empty mapping.exchange_choices
  end

  test "a provider result without an exchange is not matched to a local listing elsewhere" do
    london = Security.create!(ticker: "ABC", exchange_operating_mic: "XLON", name: "ABC plc")
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "ABC", name: "ABC Inc", country_code: "US", price_provider: "alpha_vantage")
    ])
    mapping = build_mapping(key: "ABC HOLDINGS")

    assert_no_difference "Security.count" do
      assert_not mapping.select!("ABC||alpha_vantage")
    end
    assert_nil mapping.reload.mappable
    assert_equal [ "ABC was found, but its provider doesn't say which exchange it trades on. Choose the exchange to use." ],
      mapping.errors.full_messages
    assert mapping.awaiting_exchange?
    assert_equal "XLON", mapping.exchange_choices.first.last
    assert_includes mapping.exchange_choices.map(&:last), "XNAS"

    assert mapping.select!("ABC||alpha_vantage", exchange_operating_mic: "XNAS")
    security = mapping.reload.mappable
    assert_equal [ "ABC", "XNAS", "alpha_vantage" ], [ security.ticker, security.exchange_operating_mic, security.price_provider ]
    assert_not_equal london, security
  end

  test "a provider result without an exchange waits for confirmation even when the CSV exchange has a listing" do
    london = Security.create!(ticker: "ABC", exchange_operating_mic: "XLON", name: "ABC plc")
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "ABC", name: "ABC Inc", country_code: "US", price_provider: "alpha_vantage")
    ])
    mapping = build_mapping(key: "ABC|XLON")

    assert_no_difference "Security.count" do
      assert_not mapping.select!("ABC||alpha_vantage")
    end
    assert_nil mapping.reload.mappable
    assert mapping.awaiting_exchange?
    assert_equal "XLON", mapping.exchange_choices.first.last

    assert mapping.select!("ABC||alpha_vantage", exchange_operating_mic: "XLON")
    assert_equal london, mapping.reload.mappable
  end

  test "the CSV exchange can be confirmed for a provider result without one" do
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "TSLA", name: "Tesla", country_code: "US", price_provider: "alpha_vantage")
    ])
    mapping = build_mapping(key: "TSLA|XNAS")

    assert_not mapping.select!("TSLA||alpha_vantage")
    assert_equal "XNAS", mapping.exchange_choices.first.last

    assert mapping.select!("TSLA||alpha_vantage", exchange_operating_mic: "XNAS")
    assert_equal [ "TSLA", "XNAS" ], [ mapping.reload.mappable.ticker, mapping.mappable.exchange_operating_mic ]
  end

  test "a confirmed exchange the provider lists the ticker elsewhere for is rejected" do
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "TSLA", exchange_operating_mic: "XNAS", price_provider: "twelve_data")
    ])
    mapping = build_mapping(key: "TESLA INC")

    assert_no_difference "Security.count" do
      assert_not mapping.select!("TSLA", exchange_operating_mic: "XLON")
    end
    assert_nil mapping.reload.mappable
    assert_equal [ "TSLA wasn't found on that exchange, so it wasn't mapped. Choose another result." ], mapping.errors.full_messages
  end

  test "an offline listing is accepted once its provider confirms it, and brought online on publishing" do
    msft = securities(:msft)
    msft.update!(offline: true, offline_reason: "health_check_failed")
    Security.stubs(:providers).returns([ :provider ])
    # The provider doesn't list it at first, then does.
    Security.stubs(:search_provider).returns([])
      .then.returns([ Security.new(ticker: "MSFT", exchange_operating_mic: "XNAS", price_provider: "twelve_data") ])
    mapping = build_mapping(key: "MICROSOFT CORP")

    assert_not mapping.select!("MSFT|XNAS|twelve_data")
    assert_nil mapping.reload.mappable

    assert mapping.select!("MSFT|XNAS|twelve_data")
    assert_equal msft, mapping.reload.mappable
    assert msft.reload.offline?, "a draft selection must not change the shared security"

    mapping.bring_selection_online!
    assert_not msft.reload.offline?
    assert_nil msft.offline_reason
  end

  test "an offline listing on a disabled provider is priced by the provider that confirmed it" do
    tsla = Security.create!(ticker: "TSLA", exchange_operating_mic: "XNAS", name: "Tesla",
      price_provider: "tiingo", offline: true, offline_reason: "health_check_failed")
    stub_securities_providers("twelve_data")
    Security.stubs(:provider_for).returns(nil)
    Security.stubs(:provider_for).with("twelve_data").returns(:twelve_data_provider)
    Security.stubs(:providers).returns([ :twelve_data_provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "TSLA", exchange_operating_mic: "XNAS", price_provider: "twelve_data")
    ])
    mapping = build_mapping(key: "TESLA INC")

    assert mapping.select!("tsla")
    assert_equal tsla, mapping.reload.mappable
    assert_equal "TSLA|XNAS|twelve_data", mapping.value
    assert mapping.valid?
    assert_equal "tiingo", tsla.reload.price_provider, "a draft selection must not change the shared security"

    mapping.bring_selection_online!
    tsla.reload
    assert_equal "twelve_data", tsla.price_provider
    assert_not tsla.offline?
  end

  test "an offline selection no enabled provider can price blocks publishing" do
    tsla = Security.create!(ticker: "TSLA", exchange_operating_mic: "XNAS", name: "Tesla",
      price_provider: "tiingo", offline: true, offline_reason: "health_check_failed")
    stub_securities_providers("yahoo_finance")
    Security.stubs(:providers).returns([ :yahoo_provider ])
    mapping = build_mapping(key: "TESLA INC", value: "TSLA|XNAS|twelve_data", mappable: tsla)

    assert_not mapping.valid?
    assert_equal [ "TSLA is offline and no enabled provider can price it. Enable its provider in Settings, or choose another listing." ],
      mapping.errors.full_messages

    mapping.bring_selection_online!
    assert tsla.reload.offline?
    assert_equal "tiingo", tsla.price_provider
  end

  test "an unresolved selection shows the ticker entered" do
    mapping = build_mapping(key: "TESLA INC", value: "TSLA||alpha_vantage")

    assert_equal "TSLA", mapping.selected_security_option.to_combobox_display
  end

  test "a failed selection is not replaced by an auto-match on resync" do
    mapping = build_mapping(key: "MSFT", value: "MSFX|XNAS|twelve_data")

    assert_nil mapping.mappable_for_sync(securities(:msft))
    assert_equal securities(:msft), build_mapping(key: "AAPL").mappable_for_sync(securities(:msft))
  end

  test "a typed ticker with a single local listing resolves to it" do
    Security.stubs(:providers).returns([])
    mapping = build_mapping(key: "MICROSOFT CORP")

    assert mapping.select!("msft")

    assert_equal securities(:msft), mapping.reload.mappable
  end

  test "create_mappable! preserves an auto-matched mapping whose value is untouched" do
    aapl = securities(:aapl)
    mapping = build_mapping(key: "AAPL|XNAS", mappable: aapl) # value nil, as auto-match leaves it

    Security::Resolver.expects(:new).never

    mapping.create_mappable!

    assert_equal aapl, mapping.reload.mappable, "import! must not clear an untouched auto-match"
  end

  test "create_mappable! does not re-resolve an already-mapped selection" do
    bnd = Security.create!(ticker: "BND", exchange_operating_mic: "XNAS", name: "Vanguard Total Bond ETF")
    mapping = build_mapping(key: "VANGUARD TOTAL BOND ETF MARKET", value: "BND|XNAS|", mappable: bnd)

    # Already resolved — republishing must not hit the resolver again.
    Security::Resolver.expects(:new).never

    mapping.create_mappable!

    assert_equal bnd, mapping.reload.mappable
  end

  test "select! replaces an existing security with the newly selected one" do
    mapping = build_mapping(key: "MICROSOFT CORP", value: "AAPL|XNAS|", mappable: securities(:aapl))

    assert mapping.select!("MSFT|XNAS|")

    mapping.reload
    assert_equal securities(:msft), mapping.mappable
    assert_equal "MSFT|XNAS|", mapping.value
  end

  test "auto_matched? is true only for a security matched without a user selection" do
    assert build_mapping(key: "AAPL", mappable: securities(:aapl)).auto_matched?

    assert_not build_mapping(key: "APPLE INC", value: "AAPL|XNAS|", mappable: securities(:aapl)).auto_matched?

    assert_not build_mapping(key: "UNKNOWN LABEL").auto_matched?
  end

  test "clear_selection! drops the mappable and value without erroring" do
    mapping = build_mapping(key: "VANGUARD TOTAL BOND ETF MARKET", mappable: securities(:aapl))

    Security::Resolver.expects(:new).never

    assert_nothing_raised { mapping.clear_selection! }
    mapping.reload
    assert_nil mapping.mappable
    assert_nil mapping.value
  end

  test "sync_mappings does not delete another import's security mappings" do
    other = TradeImport.create!(family: @import.family, status: :pending, date_format: "%Y-%m-%d")
    other_mapping = other.mappings.build(key: "KEEPME", type: "Import::SecurityMapping")
    other_mapping.save!(validate: false)

    create_row(ticker: "AAPL")
    @import.sync_mappings

    assert Import::SecurityMapping.exists?(other_mapping.id),
           "syncing one import must not prune another import's security mappings"
  end

  private
    def create_row(ticker:, exchange_operating_mic: nil)
      @import.rows.create!(
        source_row_number: @import.rows.count + 1,
        ticker: ticker,
        exchange_operating_mic: exchange_operating_mic.to_s,
        date: "2024-01-01",
        qty: "1",
        price: "100",
        currency: "USD"
      )
    end

    # Mirrors Import#sync_mappings, which persists mappings without validation
    # so unresolved rows can be collected before the user maps them.
    def build_mapping(key:, value: nil, mappable: nil)
      mapping = @import.mappings.build(key: key, type: "Import::SecurityMapping", value: value, mappable: mappable)
      mapping.save!(validate: false)
      mapping
    end
end
