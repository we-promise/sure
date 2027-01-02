require "test_helper"

# `supplies_classification?` and `supplies_constituents?` gate whether a
# provider is asked at all, so a provider that CAN answer and forgets to say so
# is silently never asked -- classification simply stops, a fund's holdings are
# never stored, and both read as missing data rather than as a missing line of
# code.
#
# So each declaration is checked against what the provider's
# `fetch_security_info` returns for a stubbed answer shaped like its API's.
# Where an API carries a sector, industry or holdings the provider does not map
# today (Twelve Data's profile, T-Invest's instrument), the fixture carries them
# too, so mapping them without declaring it fails here.
class Provider::SecurityCapabilityTest < ActiveSupport::TestCase
  # Read the sector from a metadata answer, but are never asked for one alone:
  # Alpha Vantage's OVERVIEW is a premium function, so asking on a free key
  # fails, is never stamped, and spends the shared daily allowance on every sync.
  CLASSIFY_ONLY_WITH_METADATA = %w[Provider::AlphaVantage].freeze

  test "every security provider has a stubbed answer below" do
    assert_equal security_providers.map(&:name).sort, ANSWERS.keys.sort,
                 "add a stubbed fetch_security_info answer for each new security provider"
  end

  # Either field is a classification: a provider that returns only an industry
  # still has to be asked. Checked both ways, so declaring everything true
  # cannot satisfy it.
  test "a provider declares a classification exactly when its answer carries one" do
    mismatched = ANSWERS.filter_map do |name, answer|
      provider, infos = instance_exec(&answer)
      classifies = infos.any? { |info| info.sector.present? || info.industry.present? }
      classifies = false if CLASSIFY_ONLY_WITH_METADATA.include?(name)

      "#{name} (answer #{classifies}, declares #{provider.supplies_classification?})" if classifies != provider.supplies_classification?
    end

    assert_empty mismatched, "supplies_classification? disagrees with the answer: #{mismatched.join(", ")}"
  end

  # A provider claiming holdings without building them would be asked once per
  # security and stamp an empty table.
  test "a provider declares constituents exactly when its answer carries them" do
    mismatched = ANSWERS.filter_map do |name, answer|
      provider, infos = instance_exec(&answer)
      holds = infos.any? { |info| info.constituents.present? }

      "#{name} (answer #{holds}, declares #{provider.supplies_constituents?})" if holds != provider.supplies_constituents?
    end

    assert_empty mismatched, "supplies_constituents? disagrees with the answer: #{mismatched.join(", ")}"
  end

  test "a provider whose classification costs a premium request is not asked for one" do
    CLASSIFY_ONLY_WITH_METADATA.each do |name|
      provider, infos = instance_exec(&ANSWERS.fetch(name))

      assert infos.any? { |info| info.sector.present? }, "#{name}'s answer no longer carries a sector"
      assert_not provider.supplies_classification?, "#{name} would be asked for a classification on every sync"
    end
  end

  # Each returns the provider and the infos its `fetch_security_info` built.
  ANSWERS = {
    "Provider::AlphaVantage" => -> {
      provider = Provider::AlphaVantage.new("test_api_key")
      provider.stubs(:throttle_request)
      client_returning(provider, "Symbol" => "AAPL", "Name" => "Apple Inc", "AssetType" => "Common Stock",
                                 "Sector" => "TECHNOLOGY", "Industry" => "ELECTRONIC COMPUTERS")
      [ provider, [ answer(provider) ] ]
    },
    "Provider::BinancePublic" => -> {
      provider = Provider::BinancePublic.new
      [ provider, [ answer(provider, symbol: "BTCUSD", mic: "BNCX") ] ]
    },
    "Provider::Eodhd" => -> {
      provider = Provider::Eodhd.new("test_api_key")
      provider.stubs(:enforce_daily_limit!)
      provider.stubs(:throttle_request)
      provider.stubs(:client).returns(client = mock)
      stock = { "General" => { "Name" => "Apple Inc", "Type" => "Common Stock", "Sector" => "Technology", "Industry" => "Consumer Electronics" } }
      etf = { "General" => { "Name" => "Vanguard Total World", "Type" => "ETF" },
              "ETF_Data" => { "Holdings" => { "MSFT.US" => { "Code" => "MSFT", "Assets_%" => "5" } } } }
      client.stubs(:get).returns(stub(body: stock.to_json)).then.returns(stub(body: etf.to_json))
      [ provider, [ answer(provider), answer(provider, symbol: "VT", mic: "ARCX") ] ]
    },
    "Provider::Mansa" => -> {
      provider = Provider::Mansa.new("test_api_key")
      provider.stubs(:enforce_daily_limit!)
      provider.stubs(:throttle_request)
      client_returning(provider, "success" => true, "data" => { "symbol" => "MTNN", "name" => "MTN Nigeria Communications Plc", "price" => 250.0 },
                                 "meta" => { "currency" => "NGN" })
      [ provider, [ answer(provider, symbol: "MTNN", mic: "XNSA") ] ]
    },
    "Provider::Mfapi" => -> {
      provider = Provider::Mfapi.new
      provider.stubs(:throttle_request)
      client_returning(provider, "meta" => { "scheme_name" => "Some Index Fund", "fund_house" => "Some AMC", "scheme_category" => "Equity Scheme - Index Funds" },
                                 "data" => [ { "date" => "01-12-2026", "nav" => "100.0" } ], "status" => "SUCCESS")
      [ provider, [ answer(provider, symbol: "120716", mic: "XBOM") ] ]
    },
    "Provider::MoexPublic" => -> {
      provider = Provider::MoexPublic.new
      provider.stubs(:resolve_instrument).returns(secid: "SBER", engine: "stock", market: "shares", board: "TQBR", currency: "RUB", name: "Sberbank", kind: "stock")
      [ provider, [ answer(provider, symbol: "SBER", mic: "MISX") ] ]
    },
    "Provider::Tiingo" => -> {
      provider = Provider::Tiingo.new("test_api_key")
      provider.stubs(:throttle_request)
      provider.stubs(:track_symbol)
      client_returning(provider, "ticker" => "AAPL", "name" => "Apple Inc", "exchangeCode" => "NASDAQ", "description" => "Makes phones")
      [ provider, [ answer(provider) ] ]
    },
    "Provider::TinkoffInvest" => -> {
      provider = Provider::TinkoffInvest.new("test-token")
      provider.stubs(:throttle_request)
      provider.stubs(:post).with("InstrumentsService", "FindInstrument", anything)
              .returns("instruments" => [ { "ticker" => "SBER", "name" => "Sberbank", "instrumentType" => "share", "classCode" => "TQBR",
                                            "uid" => "uid-sber", "apiTradeAvailableFlag" => true, "exchange" => "moex" } ])
      provider.stubs(:post).with("InstrumentsService", "GetInstrumentBy", anything)
              .returns("instrument" => { "name" => "Sberbank", "exchange" => "moex", "sector" => "financial" })
      [ provider, [ answer(provider, symbol: "SBER", mic: "MISX") ] ]
    },
    "Provider::TwelveData" => -> {
      provider = Provider::TwelveData.new("test_api_key")
      provider.stubs(:throttle_request)
      client_returning(provider, "name" => "Apple Inc", "type" => "Common Stock", "sector" => "Technology",
                                 "industry" => "Consumer Electronics", "url" => "https://example.com/logo.png")
      [ provider, [ answer(provider) ] ]
    },
    "Provider::YahooFinance" => -> {
      provider = Provider::YahooFinance.new
      provider.stubs(:throttle_request)
      provider.stubs(:fetch_cookie_and_crumb).returns([ "cookie", "crumb" ])
      provider.stubs(:authenticated_client).returns(client = mock)
      client.stubs(:get).returns(stub(body: {
        "quoteSummary" => { "result" => [ {
          "assetProfile" => { "sector" => "Technology", "industry" => "Consumer Electronics" },
          "price" => { "longName" => "Apple Inc" }, "quoteType" => { "quoteType" => "EQUITY" }
        } ], "error" => nil }
      }.to_json))
      [ provider, [ answer(provider) ] ]
    }
  }.freeze

  private
    def security_providers
      Dir[Rails.root.join("app/models/provider/*.rb")].filter_map do |path|
        klass = "Provider::#{File.basename(path, ".rb").camelize}".safe_constantize
        klass if klass.is_a?(Class) && klass.include?(Provider::SecurityConcept)
      end
    end

    def client_returning(provider, body)
      provider.stubs(:client).returns(client = mock)
      client.stubs(:get).returns(stub(body: body.to_json))
    end

    def answer(provider, symbol: "AAPL", mic: "XNAS")
      response = provider.fetch_security_info(symbol: symbol, exchange_operating_mic: mic)
      assert response.success?, "#{provider.class.name} failed on its stubbed answer: #{response.error&.message}"
      response.data
    end
end
