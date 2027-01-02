# frozen_string_literal: true

# The one combined Crypto exchange account a Bybit connection imports: the
# Unified Trading and Funding wallets together, valued in USD.
class BybitAccount < ProviderAccount
  include Encryptable

  COMBINED_ACCOUNT_ID = "combined"

  # Fiat a Bybit wallet can hold. Fiat is cash in the account, not a position.
  FIAT_CURRENCIES = %w[USD EUR GBP CHF PLN CZK HUF RON BGN SEK NOK DKK TRY BRL ARS MXN AUD CAD JPY AED KZT GEL IDR].freeze

  def self.fiat?(coin)
    FIAT_CURRENCIES.include?(coin.to_s.upcase)
  end

  def self.usd_stablecoin?(coin)
    Provider::BinancePublic::USD_STABLECOINS.include?(coin.to_s.upcase)
  end

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :bybit_item

  validates :name, :account_id, :account_type, :currency, presence: true

  def family
    bybit_item.family
  end

  # A USD figure in the family currency on a date, with whether the rate used
  # was an older one, and its date when it was. With no rate at all the figure
  # is returned unconverted and flagged stale.
  def usd_to_family(amount, date: Date.current)
    currency = family.currency
    return [ amount.to_d, false, nil ] if currency == "USD"

    rate = ExchangeRate.find_or_fetch_rate(from: "USD", to: currency, date: date)
    return [ amount.to_d, true, nil ] if rate.nil?

    stale = rate.date != date
    [ amount.to_d * rate.rate.to_d, stale, (rate.date if stale) ]
  end

  def ensure_account_provider!(target_account)
    AccountProvider.find_or_initialize_by(provider_type: self.class.name, provider_id: id).tap do |link|
      link.account = target_account
      link.save!
    end
  end
end
