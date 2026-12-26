module Provider::SecurityConcept
  extend ActiveSupport::Concern

  # NOTE: This `Security` is a lightweight Data value object used for search results.
  # Inside provider classes that `include SecurityConcept`, unqualified `Security`
  # resolves to this Data class — NOT to `::Security` (the ActiveRecord model).
  #
  # `isin` is optional: providers whose search results carry an ISIN fill it so the
  # search dropdown can show it and rank exact ISIN matches first. Others leave it nil.
  Security = Data.define(:symbol, :name, :logo_url, :exchange_operating_mic, :country_code, :currency, :isin) do
    def initialize(symbol:, name:, logo_url:, exchange_operating_mic:, country_code:, currency: nil, isin: nil)
      super
    end
  end
  # `sector` and `industry` are free text by design. Provider taxonomies
  # disagree -- EODHD's `General.Sector` is not GICS, and no two agree on
  # wording -- so a constraint here would reject a value a provider
  # legitimately returns and break ingestion for that provider.
  #
  # Defaulted in an `initialize` override, the same way the `Security` above
  # defaults `currency:`. This Data has ten implementers; without the
  # defaults every one of them would raise at construction the day these
  # fields were added.
  #
  # `constituents` is a fund's own holdings -- an array of
  # `{ticker:, exchange:, name:, weight:}`, weight being the provider's
  # percentage of fund assets and exchange the provider's own code for the
  # holding's venue (nil when it gives none). Nil for anything that is not a
  # fund, which is most securities: a fund's stored holdings are then cleared.
  # A fund whose holdings block could not be read returns
  # UNREADABLE_CONSTITUENTS instead, which keeps the stored holdings.
  #
  # `fund_weights` is what a fund or ETF holds, keyed in this application's
  # vocabulary so the provider owns the mapping of its own labels:
  #   { asset_class: { "equity" => 99.1, ... },       # % of the fund
  #     equity_region: { "north_america" => 62.0 },   # % of its equity sleeve
  #     equity_sector: { "Technology" => 24.5 },      # % of its equity sleeve
  #     category_asset_class: "commodity",            # from the fund's category
  #     leveraged_or_inverse: true }
  # Every key is optional. Nil for anything that is not a fund, or when the
  # provider has no breakdown.
  SecurityInfo = Data.define(:symbol, :name, :links, :logo_url, :description, :kind, :exchange_operating_mic,
                             :sector, :industry, :constituents, :fund_weights) do
    def initialize(symbol:, name:, links:, logo_url:, description:, kind:, exchange_operating_mic:,
                   sector: nil, industry: nil, constituents: nil, fund_weights: nil)
      super
    end
  end
  Price = Data.define(:symbol, :date, :price, :currency, :exchange_operating_mic)
  # `numerator` new shares for every `denominator` old ones, as in Security::Split.
  Split = Data.define(:symbol, :ex_date, :numerator, :denominator, :exchange_operating_mic)

  # `SecurityInfo#constituents` when the provider sent a holdings block it
  # cannot read. Distinct from nil, which means the fund lists nothing: an
  # unreadable block keeps the stored holdings. The fund is still stamped as
  # asked, so it is not fetched again on every sync.
  UNREADABLE_CONSTITUENTS = :unreadable

  def search_securities(symbol, country_code: nil, exchange_operating_mic: nil)
    raise NotImplementedError, "Subclasses must implement #search_securities"
  end

  def fetch_security_info(symbol:, exchange_operating_mic:)
    raise NotImplementedError, "Subclasses must implement #fetch_security_info"
  end

  def fetch_security_price(symbol:, exchange_operating_mic:, date:)
    raise NotImplementedError, "Subclasses must implement #fetch_security_price"
  end

  def fetch_security_prices(symbol:, exchange_operating_mic:, start_date:, end_date:)
    raise NotImplementedError, "Subclasses must implement #fetch_security_prices"
  end

  # Whether the provider can report stock splits. Providers that can override
  # this and #fetch_security_splits.
  def supports_splits?
    false
  end

  # Returns Split values with an ex-date in start_date..end_date.
  def fetch_security_splits(symbol:, exchange_operating_mic:, start_date:, end_date:)
    raise NotImplementedError, "Subclasses that support splits must implement #fetch_security_splits"
  end

  # Whether #fetch_security_prices restates closes before a split in today's
  # shares: after a 10-for-1 split, a day that closed at 500 reads 50. Stored
  # prices are what a share cost on the day (Security#as_traded_prices), so a
  # provider that does this declares it.
  def split_adjusted_prices?
    false
  end

  # Split terms up to this size are kept exactly as reported.
  MAX_EXACT_SPLIT_TERM = 10_000

  # How far, as a share of the ratio, a split may move to reach simpler terms.
  SPLIT_RATIO_TOLERANCE = Rational(1, 1_000_000)

  # A provider's split terms as whole numbers of new shares per old ones,
  # reduced: 3.0 and 1.0 become 3 and 1, and a 1.5-for-1 split becomes 3 and 2.
  # A ratio sent as a long decimal becomes the simplest one it can stand for:
  # 1.0526315789473684 is 20 for 19. Nil for terms that are missing, not
  # positive, too large to store, or change nothing.
  def split_terms(new_shares, old_shares)
    ratio = Rational(new_shares.to_s) / Rational(old_shares.to_s)
    return nil unless ratio.positive?

    ratio = ratio.rationalize(ratio * SPLIT_RATIO_TOLERANCE) if [ ratio.numerator, ratio.denominator ].max > MAX_EXACT_SPLIT_TERM
    terms = [ ratio.numerator, ratio.denominator ]
    terms unless ratio == 1 || terms.max > ::Security::Split::MAX_TERM
  rescue ArgumentError, TypeError, ZeroDivisionError
    nil
  end

  # Records a split row the provider sent but this app could not read. The
  # range stays marked checked (Security::Provided::SPLIT_CHECK_INTERVAL), so
  # without an entry a dropped split looks like an answer with no splits.
  def capture_discarded_split_row(reason, provider_key:, **metadata)
    DebugLogEntry.capture(
      category: "security_split",
      level: "warn",
      message: "#{self.class.name.demodulize} split row discarded: #{reason}",
      source: self.class.name,
      provider_key: provider_key,
      metadata: metadata.compact
    )
  end

  # Whether this provider can answer for a security's sector/industry.
  # DECLARED, not inferred from a response, because the caller has to decide
  # whether to ASK before it has one.
  #
  # `Security::Provided#import_provider_details` gates the fetch on evidence
  # that it has already asked -- a filled `sector`/`industry`, or a
  # `classification_fetched_at` stamp. Without a capability to consult, that
  # gate conflates "asked, nothing there" with "asked a provider that has
  # nothing to give", and the two need opposite handling: the first should
  # never be asked again, the second should be asked as soon as a capable
  # provider is configured.
  #
  # THE DEFAULT IS FALSE, and that is a trade rather than an obvious choice.
  # Seven of the ten security providers supply no classification, so false is
  # right for most of them and stops a per-sync fetch that answers nothing.
  # The cost: a provider added later that DOES supply one, and forgets to say
  # so, is silently never asked, and it reads as missing data rather than a
  # missing line here. A new provider that returns `sector:` or `industry:`
  # from `fetch_security_info` must override this.
  #
  # Same shape as `max_history_days` below: declared on the concept, safely
  # defaulted, overridden by the providers it applies to.
  def supplies_classification?
    false
  end

  # Whether this provider can answer for a fund's own holdings. Declared for the
  # same reason as `supplies_classification?`, and defaulting to false for the
  # same trade: the gate keys on `constituents_fetched_at`, so without a
  # capability to consult, a security synced under a provider with nothing to
  # give would be stamped with an empty table and never asked again, even after
  # a capable provider is configured. A new provider that returns
  # `constituents:` from `fetch_security_info` must override this.
  def supplies_constituents?
    false
  end

  # Maximum number of calendar days of historical data the provider can return.
  # Callers should clamp start_date to avoid requesting data beyond this window.
  # Override in subclasses with provider-specific limits.
  def max_history_days
    nil # nil means no known limit
  end
end
