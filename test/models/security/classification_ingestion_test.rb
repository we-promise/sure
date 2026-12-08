require "test_helper"

# Classification comes from the payload providers already return with a
# security's details (EODHD's `General`, Alpha Vantage's `OVERVIEW`, Yahoo's
# `assetProfile`). A security that already has its name and logo is still
# asked once more when it has no classification yet, so classification can
# cost one details call per security until it is answered.
#
# Two things here are load-bearing and neither is the happy path: the gate,
# which decides whether the call happens at all, and the precedence rules,
# which decide whether what comes back may be written.
class Security::ClassificationIngestionTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @security = securities(:aapl)
  end

  # ------------------------------------------------------------ the skip gate

  # Most securities already have a name and a logo, so a gate that asked only
  # for missing metadata would classify only newly created ones.
  test "a security with metadata but no classification is still asked, when classification is wanted" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    provider = stub_provider(info(sector: "Technology", industry: "Consumer Electronics"))

    provider.expects(:fetch_security_info).once.returns(
      provider_success_response(info(sector: "Technology", industry: "Consumer Electronics"))
    )
    @security.stubs(:price_data_provider).returns(provider)

    assert_nil @security.sector
    @security.import_provider_details(include_classification: true)

    assert_equal "Technology", @security.reload.sector
  end

  # The mirror. Once the provider has answered, the gate closes, so this is one
  # call per security rather than one per sync forever -- even when the answer
  # left the asset class blank.
  test "a security already asked of its provider is not asked again" do
    @security.update!(
      name: "Apple", logo_url: "https://example.com/aapl.png",
      sector: "Technology", industry: "Consumer Electronics"
    )
    @security.update_columns(classification_fetched_at: 1.day.ago, classification_fetched_from: "eodhd")
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
  end

  # An ETF is deliberately left without an asset class -- the wrapper does not
  # imply one -- so it never gets a source. The record of the answer closes the
  # gate instead.
  test "a wrapper the type map will not classify is still only asked once" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    import(info(kind: "ETF", sector: "Technology", industry: "Consumer Electronics"))

    assert_nil @security.reload.classification_source, "an ETF is deliberately left unsourced"

    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::TwelveData)
    provider.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
  end

  # The other direction, and the reason the gate needs BOTH halves. A `default`
  # is written by the classification defaults for cash, crypto and region --
  # things classified from their own shape, which no provider has a sector for. `price_data_provider`
  # falls back to the first configured provider, which answers nothing for a
  # crypto pair, so opening the gate on a blank sector alone would ask on every
  # sync for ever, on exactly the securities a provider cannot help with.
  test "a default classification closes the gate, since no provider improves on it" do
    @security.update!(
      name: "Apple", logo_url: "https://example.com/aapl.png",
      asset_class: "alternative_investment", asset_sub_class: "cryptocurrency",
      classification_source: "default"
    )
    provider = capable_provider("provider")
    provider.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
  end

  # A user who has answered is not asked again, whatever is still missing.
  test "a manually classified security is not asked again" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png",
                      asset_class: "equity", classification_source: "manual")
    provider = capable_provider("provider")
    provider.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
  end

  # The reason `include_classification` defaults to false. The unbounded shape
  # is the importers' cadence -- they walk every security on every sync -- so a
  # caller that has not opted in must not widen the gate and inherit that cost.
  # `HoldingsController#sync_prices` and `Family::MarketDataRefresher` are such
  # callers: each was asked for prices rather than for classification.
  test "a caller that has not opted in makes no provider call" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    provider = capable_provider("provider")
    provider.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details

    assert_nil @security.reload.sector
  end

  test "a locked security is not asked, even when it has no classification" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png", classification_locked: true)
    provider = capable_provider("provider")
    provider.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
  end

  # The gate is not the only thing protecting a locked security, and it cannot
  # be: a locked security that is missing its NAME still fetches, for metadata
  # reasons, and the response carries classification whether we asked for it or
  # not. The write itself has to refuse as well. Without the guard inside
  # `classification_attributes_from` this is where the lock leaks.
  test "a locked security fetched for its metadata is still not classified" do
    @security.update!(name: nil, logo_url: nil, website_url: nil, classification_locked: true)
    @security.stubs(:price_data_provider).returns(
      stub_provider(info(kind: "Common Stock", sector: "Technology", industry: "Consumer Electronics"))
    )

    @security.import_provider_details

    @security.reload
    assert_nil @security.asset_class, "the lock leaked: a locked security was classified"
    assert_nil @security.sector
    assert_nil @security.classification_source
  end

  # --------------------------------------------------------- what is written

  test "sector and industry are taken from the provider" do
    import(info(sector: "Technology", industry: "Consumer Electronics"))

    assert_equal "Technology", @security.reload.sector
    assert_equal "Consumer Electronics", @security.industry
  end

  test "a common stock is classified as equity, and the provider is recorded as the source" do
    import(info(kind: "Common Stock"))

    assert_equal "equity", @security.reload.asset_class
    assert_equal "stock", @security.asset_sub_class
    assert_equal "provider", @security.classification_source
  end

  # A bond ETF and an equity ETF are the same wrapper around different asset
  # classes. Answering "equity" for both would put a figure in the allocation
  # chart that nothing supports, so the wrapper types are left unclassified.
  test "an ETF is not given an asset class, because its wrapper does not imply one" do
    import(info(kind: "ETF", sector: "Technology"))

    assert_nil @security.reload.asset_class
    assert_nil @security.classification_source
    assert_equal "Technology", @security.sector, "sector is still carried through"
  end

  # The security is classified first, so an empty answer that wrote nil over
  # those values would show up as a change rather than nil landing on nil.
  test "a provider that returns no classification writes nothing" do
    @security.update_columns(sector: "Existing", industry: "Existing", asset_class: "fixed_income",
                             asset_sub_class: nil, classification_source: "provider")

    import(info, force: true)

    assert_equal "Existing", @security.reload.sector
    assert_equal "Existing", @security.industry
    assert_equal "fixed_income", @security.asset_class
    assert_equal "provider", @security.classification_source
  end

  # `update` runs Security's validations, and a row can hold a value the model
  # now refuses (`region` has no check constraint). The stamp is written only
  # once the answer is stored, or the gate would close on an answer that never
  # landed.
  # The refusal is stamped, not retried: an unstamped row is asked again on
  # every sync, and each ask costs a provider request.
  test "an answer the security could not store is recorded and logged, so the next sync does not ask again" do
    @security.update_columns(region: "atlantis", name: "Apple", logo_url: "https://example.com/aapl.png")
    provider = stub_provider(info(sector: "Technology"))
    @security.stubs(:price_data_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(message: "Security details refused by validation").count }, 1 do
      @security.import_provider_details(include_classification: true)
    end

    assert_nil @security.reload.sector, "precondition: the write was refused"
    assert_not_nil @security.classification_fetched_at, "a refused answer was left unrecorded, so every sync would ask again"

    provider.expects(:fetch_security_info).never
    @security.import_provider_details(include_classification: true)
  end

  # ---------------------------------------------------------- precedence

  test "a manual classification is not replaced by a provider" do
    @security.update!(asset_class: "fixed_income", asset_sub_class: "bond", classification_source: "manual")

    import(info(kind: "Common Stock"))

    assert_equal "fixed_income", @security.reload.asset_class
    assert_equal "manual", @security.classification_source
  end

  # The provider outranks a default: a default is what we guessed from the
  # instrument's shape, and the provider actually knows.
  test "a default classification is replaced by a provider" do
    @security.update!(asset_class: "equity", asset_sub_class: "etf", classification_source: "default")

    import(info(kind: "Common Stock"))

    assert_equal "stock", @security.reload.asset_sub_class
    assert_equal "provider", @security.classification_source
  end

  test "a sector a user already corrected is not restated" do
    @security.update!(sector: "Hand-picked", classification_source: "manual")

    import(info(sector: "Technology", industry: "Consumer Electronics"))

    assert_equal "Hand-picked", @security.reload.sector
    assert_equal "Consumer Electronics", @security.industry, "an empty field is still filled"
  end

  # ------------------------------------------------------- the blast radius

  # SecurityInfo is a Data with ten implementers. Seven of them are not
  # wired here and still construct it with the original seven arguments; if the
  # new fields had no defaults, every one of them would raise.
  test "the original seven arguments still construct a SecurityInfo" do
    built = Provider::SecurityConcept::SecurityInfo.new(
      symbol: "AAPL", name: "Apple", links: nil, logo_url: nil,
      description: nil, kind: "Common Stock", exchange_operating_mic: "XNAS"
    )

    assert_nil built.sector
    assert_nil built.industry
  end

  # Without the capability check, the gate closes only when
  # `classification_source`, `sector` or `industry` fills, or a capable answer
  # is stamped. A provider that supplies none of them never closes it, so that
  # security would be re-asked on EVERY sync, for ever.
  test "a provider that cannot classify is not asked again and again" do
    # Metadata present from the outset, or `import_provider_details` refetches
    # for a METADATA reason -- a missing name plus logo -- and the test would be
    # asserting something other than the classification gate.
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")

    incapable = capable_provider("incapable", classification: false)
    incapable.stubs(:class).returns(Provider::TwelveData)
    incapable.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(incapable)

    @security.import_provider_details(include_classification: true)

    assert_nil @security.reload.sector, "an incapable provider somehow classified the security"
  end

  # The other side, so the fix is not "never classify".
  test "a provider that can classify is still asked" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")

    capable = capable_provider("capable")
    capable.stubs(:class).returns(Provider::Eodhd)
    capable.expects(:fetch_security_info).once.returns(
      provider_success_response(
        Provider::SecurityConcept::SecurityInfo.new(
          symbol: "AAPL", name: nil, links: nil, logo_url: nil, description: nil,
          kind: nil, exchange_operating_mic: "XNAS", sector: "Technology", industry: "Consumer Electronics"
        )
      )
    )
    @security.stubs(:price_data_provider).returns(capable)

    @security.import_provider_details(include_classification: true)

    assert_equal "Technology", @security.reload.sector
  end

  # ------------------------------------------------ an empty answer is remembered

  # The gate closes only when a source, a sector or an industry fills, and an
  # answer with none of them fills nothing. The stamp records that the provider
  # was asked, so it is not asked again on every sync.
  test "a capable provider that answers with nothing is asked once" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).once.returns(provider_success_response(info))
    @security.stubs(:price_data_provider).returns(provider)

    assert_nil @security.classification_fetched_at
    @security.import_provider_details(include_classification: true)
    assert_not_nil @security.reload.classification_fetched_at, "the empty answer was not recorded"

    @security.import_provider_details(include_classification: true)
  end

  test "a failed answer is not recorded, so the next sync asks again" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).twice.returns(
      provider_error_response(StandardError.new("rate limited")),
      provider_success_response(info)
    )
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
    assert_nil @security.reload.classification_fetched_at, "a failure was recorded as an answer"

    @security.import_provider_details(include_classification: true)
    assert_not_nil @security.reload.classification_fetched_at
  end

  test "an answer with a sector is written and recorded" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")

    import(info(sector: "Technology"))

    @security.reload
    assert_equal "Technology", @security.sector
    assert_not_nil @security.classification_fetched_at
  end

  # Capability gates the ask, not the record: a security synced under a
  # provider that cannot classify must still be asked once a capable provider
  # is configured.
  test "a provider that cannot classify leaves no record" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    incapable = capable_provider("incapable", classification: false)
    incapable.stubs(:class).returns(Provider::TwelveData)
    incapable.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(incapable)

    @security.import_provider_details(include_classification: true)

    assert_nil @security.reload.classification_fetched_at
  end

  # The two above never reach the fetch, so they cannot see a stamp written on
  # every successful answer. A missing name forces the fetch for a metadata
  # reason; the answer must still not be recorded as a classification ask, or
  # the security would never be asked once a capable provider is configured.
  test "a provider that cannot classify, fetched for its metadata, leaves no record" do
    @security.update!(name: nil, logo_url: nil, website_url: nil)
    incapable = capable_provider("incapable", classification: false)
    incapable.stubs(:class).returns(Provider::TwelveData)
    incapable.expects(:fetch_security_info).once.returns(provider_success_response(info))
    @security.stubs(:price_data_provider).returns(incapable)

    @security.import_provider_details(include_classification: true)

    assert_nil @security.reload.classification_fetched_at
  end

  # Same for a caller that did not ask for a classification: the importers
  # must still ask on their next pass. The answer it fetched is still applied.
  test "a metadata-only fetch that supplies just a sector leaves classification open" do
    @security.update!(name: nil, logo_url: nil, website_url: nil)
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).once.returns(provider_success_response(info(sector: "Technology")))
    @security.stubs(:price_data_provider).returns(provider)

    assert_changes -> { @security.reload.sector }, from: nil, to: "Technology" do
      @security.import_provider_details
    end
    assert_nil @security.reload.classification_fetched_at
  end

  test "a locked security leaves no record" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png", classification_locked: true)
    provider = capable_provider("provider")
    provider.expects(:fetch_security_info).never
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)

    assert_nil @security.reload.classification_fetched_at
  end

  # A forced refresh still asks a security already recorded, and still takes
  # what the provider now has.
  test "clear_cache asks a recorded security again" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    @security.update_columns(classification_fetched_at: 1.day.ago, classification_fetched_from: "eodhd")
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).once.returns(provider_success_response(info(sector: "Technology")))
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true, clear_cache: true)

    assert_equal "Technology", @security.reload.sector
  end

  # ------------------------------------------- the record belongs to a provider

  # The stamp says "this provider was asked and had nothing". A different
  # provider has not been asked, so a remap opens the gate again.
  test "a security moved to another provider is asked again" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    @security.update_columns(price_provider: "eodhd", classification_fetched_at: 1.day.ago,
                             classification_fetched_from: "eodhd")

    @security.update!(price_provider: "yahoo_finance")

    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::YahooFinance)
    provider.expects(:fetch_security_info).once.returns(provider_success_response(info(sector: "Technology")))
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)

    assert_equal "Technology", @security.reload.sector
  end

  test "the record names the provider that answered" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.stubs(:fetch_security_info).returns(provider_success_response(info))
    @security.stubs(:price_data_provider).returns(provider)

    assert_nil @security.classification_fetched_from
    @security.import_provider_details(include_classification: true)

    assert_equal "eodhd", @security.reload.classification_fetched_from
  end

  # Most importers leave `price_provider` blank, so the security is priced by
  # whichever provider is first in the enabled list. Changing that list does
  # not touch the row, and the provider now answering has not been asked.
  test "a security with no assigned provider is asked again when the default provider changes" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png", price_provider: nil)
    first = capable_provider("first")
    first.stubs(:class).returns(Provider::Eodhd)
    first.expects(:fetch_security_info).once.returns(provider_success_response(info))
    Security.stubs(:providers).returns([ first ])

    @security.import_provider_details(include_classification: true)
    assert_not_nil @security.reload.classification_fetched_at, "precondition: the empty answer was recorded"

    second = capable_provider("second")
    second.stubs(:class).returns(Provider::YahooFinance)
    second.expects(:fetch_security_info).once.returns(provider_success_response(info(sector: "Technology")))
    Security.stubs(:providers).returns([ second ])

    @security.import_provider_details(include_classification: true)

    assert_equal "Technology", @security.reload.sector
    assert_equal "yahoo_finance", @security.classification_fetched_from
  end

  test "a security with no assigned provider is not asked again while the default stays the same" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png", price_provider: nil)
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).once.returns(provider_success_response(info))
    Security.stubs(:providers).returns([ provider ])

    @security.import_provider_details(include_classification: true)
    @security.reload.import_provider_details(include_classification: true)
  end

  # Recorded before the provider was: nothing says who answered, so the
  # provider now pricing the security is asked once and the record completed.
  test "a record that names no provider is asked once more" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
    @security.update_columns(classification_fetched_at: 1.day.ago, classification_fetched_from: nil)
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).once.returns(provider_success_response(info))
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
    @security.reload.import_provider_details(include_classification: true)

    assert_equal "eodhd", @security.classification_fetched_from
  end

  # --------------------------------------- a write made while the provider answers

  # The provider is asked over the network, and the row can change before it
  # answers. Precedence is decided against the row as it is when the answer is
  # written, not as it was when this instance was loaded.
  test "a manual classification written while the provider answers is kept" do
    answer_after(-> { Security.where(id: @security.id).update_all(asset_class: "fixed_income", asset_sub_class: "bond", classification_source: "manual") },
                 info(kind: "Common Stock"))

    assert_nil @security.classification_source, "the instance must not know about the manual write"
    @security.import_provider_details(include_classification: true)

    @security.reload
    assert_equal "fixed_income", @security.asset_class
    assert_equal "bond", @security.asset_sub_class
    assert_equal "manual", @security.classification_source
  end

  test "a sector written while the provider answers is kept" do
    answer_after(-> { Security.where(id: @security.id).update_all(sector: "Hand-picked") },
                 info(sector: "Technology"))

    @security.import_provider_details(include_classification: true)

    assert_equal "Hand-picked", @security.reload.sector
  end

  test "a lock set while the provider answers is honoured" do
    answer_after(-> { Security.where(id: @security.id).update_all(classification_locked: true) },
                 info(kind: "Common Stock", sector: "Technology"))

    @security.import_provider_details(include_classification: true)

    @security.reload
    assert_nil @security.asset_class
    assert_nil @security.sector
  end

  # A lock set mid-answer rejects the sector, so nothing is stored. Stamping
  # that empty write anyway would keep the security from being asked again
  # once the lock is lifted.
  test "a lock set while the provider answers leaves no record" do
    answer_after(-> { Security.where(id: @security.id).update_all(classification_locked: true) },
                 info(sector: "Technology"))

    @security.import_provider_details(include_classification: true)

    assert_nil @security.reload.classification_fetched_at
  end

  # ------------------------------- a provider that cannot classify claims none

  # Twelve Data reports an instrument type but no sector. Mapping that type to
  # an asset class stamped `provider` as the source, which closed the gate for
  # good: a capable provider configured later was never asked.
  test "an instrument type from a provider that cannot classify claims no classification" do
    @security.update!(name: nil, logo_url: nil, website_url: nil)
    incapable = capable_provider("incapable", classification: false)
    incapable.stubs(:class).returns(Provider::TwelveData)
    incapable.expects(:fetch_security_info).once.returns(provider_success_response(info(kind: "Common Stock")))
    @security.stubs(:price_data_provider).returns(incapable)

    @security.import_provider_details(include_classification: true)

    @security.reload
    assert_nil @security.asset_class
    assert_nil @security.classification_source
  end

  test "a capable provider is asked after one that cannot classify reported the instrument type" do
    @security.update!(name: nil, logo_url: nil, website_url: nil)
    incapable = capable_provider("incapable", classification: false)
    incapable.stubs(:class).returns(Provider::TwelveData)
    incapable.stubs(:fetch_security_info).returns(
      provider_success_response(Provider::SecurityConcept::SecurityInfo.new(
        symbol: "AAPL", name: "Apple", links: "https://apple.com", logo_url: nil, description: nil,
        kind: "Common Stock", exchange_operating_mic: "XNAS"
      ))
    )
    @security.stubs(:price_data_provider).returns(incapable)
    @security.import_provider_details(include_classification: true)

    capable = capable_provider("capable")
    capable.stubs(:class).returns(Provider::Eodhd)
    capable.expects(:fetch_security_info).once.returns(provider_success_response(info(kind: "Common Stock", sector: "Technology")))
    @security.stubs(:price_data_provider).returns(capable)
    @security.import_provider_details(include_classification: true)

    @security.reload
    assert_equal "Technology", @security.sector
    assert_equal "equity", @security.asset_class
    assert_equal "provider", @security.classification_source
  end

  # A sector with no asset class -- written by a provider that mapped no
  # class, or approved on its own -- leaves the asset class unanswered, so a
  # capable provider is still asked, once.
  test "a security with a sector but no asset class is asked once by a capable provider" do
    @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png", sector: "Technology")
    provider = capable_provider("provider")
    provider.stubs(:class).returns(Provider::Eodhd)
    provider.expects(:fetch_security_info).once.returns(provider_success_response(info(kind: "Common Stock", sector: "Information Technology")))
    @security.stubs(:price_data_provider).returns(provider)

    @security.import_provider_details(include_classification: true)
    @security.import_provider_details(include_classification: true)

    @security.reload
    assert_equal "equity", @security.asset_class
    assert_equal "Technology", @security.sector, "a sector already set is not restated"
  end

  private
    # A provider whose answer arrives after `writer` has changed the row.
    def answer_after(writer, data)
      @security.update!(name: "Apple", logo_url: "https://example.com/aapl.png")
      response = provider_success_response(data)
      provider = capable_provider("provider")
      provider.stubs(:class).returns(Provider::TwelveData)
      provider.define_singleton_method(:fetch_security_info) do |**|
        writer.call
        response
      end
      @security.stubs(:price_data_provider).returns(provider)
    end

    def info(sector: nil, industry: nil, kind: nil)
      Provider::SecurityConcept::SecurityInfo.new(
        symbol: "AAPL", name: nil, links: nil, logo_url: nil, description: nil,
        kind: kind, exchange_operating_mic: "XNAS", sector: sector, industry: industry
      )
    end

    def stub_provider(data)
      provider = capable_provider("provider")
      provider.stubs(:class).returns(Provider::TwelveData)
      provider.stubs(:fetch_security_info).returns(provider_success_response(data))
      provider
    end

    def import(data, force: false)
      @security.stubs(:price_data_provider).returns(stub_provider(data))
      @security.import_provider_details(include_classification: true, clear_cache: force)
    end
end
