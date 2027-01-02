# frozen_string_literal: true

class BinanceAccount < ApplicationRecord
  include CurrencyNormalizable, Encryptable

  STABLECOINS = %w[USDT BUSD FDUSD TUSD USDC DAI].freeze

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :binance_item

  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true

  def current_account
    account
  end

  # Symbols this sync already reported as untrackable, so a symbol repeated
  # across many trades and holdings is checked once rather than once each.
  def reported_unresolvable_symbols
    @reported_unresolvable_symbols ||= Set.new
  end

  def ensure_account_provider!(linked_account = nil)
    acct = linked_account || current_account
    return nil unless acct

    AccountProvider
      .find_or_initialize_by(provider_type: "BinanceAccount", provider_id: id)
      .tap do |ap|
        ap.account = acct
        ap.save!
      end
  rescue StandardError => e
    Rails.logger.warn("BinanceAccount #{id}: failed to link account provider — #{e.class}: #{e.message}")
    nil
  end
end
