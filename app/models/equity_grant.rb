# A stock award (RSUs or options) with its vesting schedule, on an Investment
# account. The Grants tab is on "stock_plan" accounts, and stays on one whose
# subtype is changed later while it has grants, which can still be added to.
#
# Grants are tracked alongside the account, not as holdings: vests don't create
# lots, so they don't change the account's balance or net worth.
class EquityGrant < ApplicationRecord
  # The provider couldn't be asked, so whether the ticker exists isn't known yet.
  SecurityLookupFailed = Class.new(StandardError)

  GRANT_TYPES = %w[rsu option].freeze
  # What the unit and price columns hold (15 whole digits for a strike price).
  AMOUNT_LIMIT = 10**15

  belongs_to :account
  belongs_to :security, optional: true
  has_many :vests, -> { order(:vest_date) }, class_name: "EquityVest", dependent: :destroy, inverse_of: :equity_grant

  enum :grant_type, GRANT_TYPES.index_by(&:itself), validate: true

  before_validation :normalize
  before_validation :forget_old_security, if: :ticker_changed?

  validates :ticker, presence: true, length: { maximum: 20 }
  validates :grant_identifier, length: { maximum: 100 }, uniqueness: { scope: :account_id }, allow_nil: true
  validates :notes, length: { maximum: 500 }
  validates :total_units, numericality: { greater_than: 0, less_than: AMOUNT_LIMIT }, allow_nil: true
  validates :strike_price, numericality: { greater_than_or_equal_to: 0, less_than: AMOUNT_LIMIT }, allow_nil: true
  validate :account_is_an_investment, :dates_exist

  # The ticker's security is looked up when the ticker changes, in the
  # background, so rendering a grant never calls a price provider. Queued on
  # the save that changed it, as an import can save the grant again before it
  # commits.
  after_save :resolve_security_later, if: :saved_change_to_ticker?

  scope :ordered, -> { order(Arel.sql("grant_date IS NULL, grant_date"), :created_at) }

  # Reads the latest stored prices of all the grants' securities at once, for a
  # list, instead of one query per grant.
  def self.load_latest_prices(grants)
    newest = Security::Price.where(security_id: grants.filter_map(&:security_id).uniq)
                            .group(:security_id).select(:security_id, "MAX(date) AS date")
    prices = Security::Price.joins("INNER JOIN (#{newest.to_sql}) newest ON newest.security_id = security_prices.security_id AND newest.date = security_prices.date")
                            .group_by(&:security_id)
    grants.each { |grant| grant.latest_prices = prices.fetch(grant.security_id, []) }
  end

  # Asks again for the grants whose lookup failed or was never queued. A ticker
  # no provider knows isn't one of them: it has an offline security.
  def self.resolve_missing_securities_later
    where(security_id: nil).find_each(&:resolve_security_later)
  end

  # Names by id that tell an account's grants apart: ones with the same label
  # also get their type, and ones of the same type a number.
  def self.labels(grants)
    grants.group_by(&:label).each_with_object({}) do |(label, alike), labels|
      alike.group_by(&:grant_type).each do |type, same|
        type_name = I18n.t("equity_grants.types.#{type}") if alike.size > same.size
        same.sort_by { |grant| [ grant.created_at, grant.id ] }.each.with_index(1) do |grant, number|
          labels[grant.id] = [ label, type_name, ("##{number}" if same.many?) ].compact.join(" · ")
        end
      end
    end
  end

  def label
    [ ticker, grant_identifier, grant_date && I18n.l(grant_date, format: :long) ].compact.join(" · ")
  end

  def forfeited?(as_of: Date.current)
    forfeited_on.present? && forfeited_on <= as_of
  end

  # Ends the grant, e.g. after leaving the company: vests after the date stop
  # counting. A grant already forfeited keeps its date.
  def forfeit!(on: Date.current)
    with_lock { update!(forfeited_on: on) if forfeited_on.nil? }
  end

  # Vests count as vested once their date has passed, unless they fall after
  # the grant was forfeited.
  def vested_units(as_of: Date.current)
    vests.select { |v| v.vested?(as_of: as_of) }.sum(&:units)
  end

  def unvested_units(as_of: Date.current)
    scheduled = vests.reject { |v| v.vest_date <= as_of || v.forfeited? }.sum(&:units)
    return scheduled if total_units.blank? || forfeited_on.present?

    # Units granted but not yet scheduled are still outstanding.
    [ total_units - vested_units(as_of: as_of), scheduled ].max
  end

  # Whether the schedule adds up to more than was granted. Either number could
  # be the wrong one, so both are kept and the grant says so.
  def overscheduled?
    total_units.present? && vests.sum(&:units) > total_units
  end

  # The prices of one day: more than one when it's quoted in several currencies,
  # with the account's own first.
  def latest_prices=(prices)
    prices = prices.sort_by { |price| [ price.currency == account.currency ? 0 : 1, price.currency ] } if prices.many?
    @priced_security_id = security_id
    @latest_prices = prices.map { |price| Money.new(price.price, price.currency) }
  end

  # The latest stored price of the grant's security, read again when that
  # changes. Nil until the security has been resolved and priced.
  def latest_price = latest_prices.first

  # What one unit is worth today: the share price for RSUs, the amount above
  # the strike for options (never negative). Nil for an option without a
  # strike, since its value can't be known. A strike is in the currency the
  # share trades in, so an option quoted in several has no known value either.
  def unit_value
    return nil if latest_price.nil?
    return latest_price if rsu?
    return nil if strike_price.nil? || latest_prices.many?

    strike = Money.new(strike_price, latest_price.currency)
    latest_price > strike ? latest_price - strike : Money.new(0, latest_price.currency)
  end

  def unvested_value(as_of: Date.current)
    unit_value && unit_value * unvested_units(as_of: as_of)
  end

  # Finds the ticker's security, unless the grant already names one, and has
  # its prices imported. The nightly import keeps them current from then on
  # (Security::Price::FollowedWindows). Raises SecurityLookupFailed when a
  # provider that failed could still have the answer, except on the last try,
  # which takes what the others found.
  def resolve_security!(last_try: false)
    looked_up = ticker
    found = security || exact_security_for(looked_up, last_try:)
    return unless found

    # The lookup can be slow. A ticker edited meanwhile has its own lookup, so
    # this one's answer is dropped.
    kept = self.class.where(id: id, ticker: looked_up, security_id: [ nil, found.id ])
                     .update_all(security_id: found.id, updated_at: Time.current)
    return if kept.zero?

    ImportFollowedSecurityPricesJob.perform_later(found.id)
    found
  end

  # Queued here once everything has committed, not by the job's own wait, so a
  # queue that is down can't interrupt what saved the grant, such as a restore.
  # The nightly import asks again (resolve_missing_securities_later).
  def resolve_security_later
    ActiveRecord.after_all_transactions_commit do
      EquityGrantSecurityJob.perform_later(self)
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "security_resolution",
        level: "error",
        message: "Couldn't queue the lookup of a stock plan grant's security",
        source: self.class.name,
        account: account,
        metadata: { equity_grant_id: id, ticker: ticker, error: "#{e.class}: #{e.message}" }
      )
    end
  end

  private
    def latest_prices
      self.class.load_latest_prices([ self ]) unless defined?(@latest_prices) && @priced_security_id == security_id
      @latest_prices
    end

    def normalize
      self.ticker = ticker.to_s.strip.upcase.presence
      self.grant_identifier = grant_identifier.to_s.strip.presence
      self.notes = notes.to_s.strip.presence
    end

    # The old ticker's security would price the new one until the lookup ran.
    # One assigned together with the ticker is the new ticker's own. Marked as
    # changed, so it's also cleared when a lookup stored it after this grant
    # was loaded.
    def forget_old_security
      return if security_id_changed?

      self.security = nil
      security_id_will_change!
    end

    # The resolver falls back to the closest listing it finds, which would value
    # the grant as another company's shares.
    def exact_security_for(ticker, last_try:)
      # With no provider to ask, a ticker that isn't stored isn't known to be
      # wrong. The resolver would store it as offline, and it would never be
      # looked up again. Left without one, the nightly import asks again.
      return if Security.providers.empty? && !Security.exists?(ticker: ticker)

      home = home_listing_for(ticker, last_try:)
      resolver = Security::Resolver.new(ticker, exchange_operating_mic: home&.exchange_operating_mic, country_code: home&.country_code&.upcase)
      match = resolver.resolve
      pending = match&.offline_reason == "resolution_pending"
      abroad = home && match && listing_country(home) != listing_country(match)
      return match if match && resolver.names?(match) && !pending && !abroad

      raise SecurityLookupFailed, ticker if !last_try && (pending || abroad || resolver.provider_search_technical_failure?)
    end

    # A stored country can be a guess, so the exchange's own counts first.
    def listing_country(listing) = listing.exchange_country || listing.country_code&.upcase

    # Two companies can share a ticker in different countries, so a listing in
    # the family's own is preferred. Without one the resolver looks everywhere:
    # an employer's stock is often listed abroad. A listing already stored needs
    # no provider, so an outage doesn't hold it up.
    def home_listing_for(ticker, last_try:)
      country = account.family.country&.upcase
      return if country.blank?

      # On an exchange no country is known for, the stored one counts unless it's a guess.
      stored = Security.online.where(ticker: ticker).where.not(exchange_operating_mic: [ nil, "" ]).find do |listing|
        listing_country(listing) == country && (listing.exchange_country || !listing.country_hint?)
      end
      return stored if stored

      failed = false
      listings = Security.search_provider(ticker, country_code: country, technical_failure: ->(_provider) { failed = true })
      home = listings.find { |listing| listing.ticker&.upcase == ticker && listing_country(listing) == country }
      # The provider that failed may be the one that has it.
      raise SecurityLookupFailed, ticker if failed && home.nil? && !last_try

      home
    end

    def account_is_an_investment
      errors.add(:account, :not_an_investment) unless account&.investment?
    end

    # One that can't be read, such as February 30, is cast to nil, which would
    # clear the date instead.
    def dates_exist
      %i[grant_date forfeited_on].each do |name|
        errors.add(name, :invalid) if self[name].nil? && read_attribute_before_type_cast(name).present?
      end
    end
end
