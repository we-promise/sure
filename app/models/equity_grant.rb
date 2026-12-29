# A stock award (RSUs or options) with its vesting schedule, on an Investment
# account. New ones are entered on the "stock_plan" subtype, and a grant stays
# valid if its account's subtype is changed later.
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
  validate :account_is_an_investment

  # The ticker's security is looked up when the ticker changes, in the
  # background, so rendering a grant never calls a price provider. Queued on
  # the save that changed it, as an import can save the grant again before it
  # commits; the job itself waits for the commit (ApplicationJob).
  after_save :resolve_security_later, if: :saved_change_to_ticker?

  scope :ordered, -> { order(Arel.sql("grant_date IS NULL, grant_date"), :created_at) }

  # Reads the latest stored price of all the grants' securities at once, for a
  # list, instead of one query per grant.
  def self.load_latest_prices(grants)
    prices = Security::Price.where(security_id: grants.filter_map(&:security_id).uniq)
                            .select("DISTINCT ON (security_id) security_prices.*")
                            .order(:security_id, date: :desc)
                            .index_by(&:security_id)
    grants.each { |grant| grant.latest_price = prices[grant.security_id] }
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

  def latest_price=(price)
    @priced_security_id = security_id
    @latest_price = price && Money.new(price.price, price.currency)
  end

  # The latest stored price of the grant's security, read again when that
  # changes. Nil until the security has been resolved and priced.
  def latest_price
    self.latest_price = security&.prices&.order(date: :desc)&.first unless defined?(@latest_price) && @priced_security_id == security_id
    @latest_price
  end

  # What one unit is worth today: the share price for RSUs, the amount above
  # the strike for options (never negative). Nil for an option without a
  # strike, since its value can't be known. A strike is in the currency the
  # share trades in.
  def unit_value
    return nil if latest_price.nil?
    return latest_price if rsu?
    return nil if strike_price.nil?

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

  private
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
      home = home_listing_for(ticker, last_try:)
      resolver = Security::Resolver.new(ticker, exchange_operating_mic: home&.exchange_operating_mic, country_code: home&.country_code&.upcase)
      match = resolver.resolve
      pending = match&.offline_reason == "resolution_pending"
      # A stored country can be a guess, so the exchange's own counts first.
      abroad = home && match && [ home, match ].map { |listing| listing.exchange_country || listing.country_code&.upcase }.uniq.many?
      return match if match&.ticker&.upcase == ticker && !pending && !abroad

      raise SecurityLookupFailed, ticker if !last_try && (pending || abroad || resolver.provider_search_technical_failure?)
    end

    # Two companies can share a ticker in different countries, so a listing in
    # the family's own is preferred. Without one the resolver looks everywhere:
    # an employer's stock is often listed abroad. A listing already stored needs
    # no provider, so an outage doesn't hold it up.
    def home_listing_for(ticker, last_try:)
      country = account.family.country
      return if country.blank?

      stored = Security.online.where(ticker: ticker, country_code: country.upcase).find { |listing| listing.exchange_operating_mic.present? && !listing.country_hint? }
      return stored if stored

      failed = false
      listings = Security.search_provider(ticker, country_code: country, technical_failure: ->(_provider) { failed = true })
      home = listings.find { |listing| listing.ticker&.upcase == ticker && listing.country_code&.upcase == country.upcase }
      # The provider that failed may be the one that has it.
      raise SecurityLookupFailed, ticker if failed && home.nil? && !last_try

      home
    end

    def account_is_an_investment
      errors.add(:account, :not_an_investment) unless account&.investment?
    end

    def resolve_security_later
      EquityGrantSecurityJob.perform_later(self)
    end
end
