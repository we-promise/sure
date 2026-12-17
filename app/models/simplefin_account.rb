class SimplefinAccount < ApplicationRecord
  include Encryptable

  # Encrypt raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
    encrypts :raw_holdings_payload
  end

  belongs_to :simplefin_item

  # Legacy association via foreign key (will be removed after migration)
  has_one :account, dependent: :nullify, foreign_key: :simplefin_account_id

  # New association through account_providers
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :account_type, :currency, presence: true
  validates :account_id, uniqueness: { scope: :simplefin_item_id, allow_nil: true }
  validates :balance_sign_override, inclusion: { in: %w[credit debt], allow_nil: true }
  validate :has_balance
  validate :respect_verified_currency, if: -> { persisted? && will_save_change_to_currency? }
  before_update :preserve_activity_currency, if: :will_save_change_to_currency?

  # Rows without an explicit currency inherit the source denomination at
  # import time, not the denomination of a later replacement connection.
  def self.with_activity_currency(rows, currency)
    rows.map do |row|
      row.with_indifferent_access[:currency].present? ? row : row.merge("currency" => currency)
    end
  end

  # Helper to get account using new system first, falling back to legacy
  def current_account
    linked_account || account
  end

  # Summary of transaction activity derived from raw_transactions_payload.
  # Used by the setup UI and ReplacementDetector to distinguish live vs dormant
  # accounts without re-parsing the payload at every call site.
  def activity_summary
    ActivitySummary.new(raw_transactions_payload)
  end

  # Ensure there is an AccountProvider link for this SimpleFin account and its current Account.
  # Safe and idempotent; returns the AccountProvider or nil if no account is associated yet.
  def ensure_account_provider!
    acct = current_account
    return nil unless acct

    provider = AccountProvider
      .find_or_initialize_by(provider_type: "SimplefinAccount", provider_id: id)
      .tap do |p|
        p.account = acct
        p.save!
      end

    # Reload the association so future accesses don't return stale/nil value
    reload_account_provider

    provider
  rescue => e
    Rails.logger.warn("SimplefinAccount##{id}: failed to ensure AccountProvider link: #{e.class} - #{e.message}")
    nil
  end

  def upsert_simplefin_snapshot!(account_snapshot)
    # Convert to symbol keys or handle both string and symbol keys
    snapshot = account_snapshot.with_indifferent_access

    # Map SimpleFin field names to our field names
    update!(
      current_balance: parse_balance(snapshot[:balance]),
      available_balance: parse_balance(snapshot[:"available-balance"]),
      currency: parse_currency(snapshot[:currency]),
      account_type: snapshot["type"] || "unknown",
      account_subtype: snapshot["subtype"],
      name: snapshot[:name],
      account_id: snapshot[:id],
      balance_date: parse_balance_date(snapshot[:"balance-date"]),
      extra: snapshot[:extra],
      org_data: snapshot[:org],
      raw_payload: account_snapshot
    )
  end

  def upsert_simplefin_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  private

    # Balance-only discovery can change currency without importing activity.
    # Full imports label old rows before matching transaction IDs instead.
    def preserve_activity_currency
      return if will_save_change_to_raw_transactions_payload?

      previous, rows = self.class.where(id: id).lock.pick(:currency, :raw_transactions_payload)
      return if previous == currency || rows.blank?

      self.raw_transactions_payload = self.class.with_activity_currency(rows, previous)
    end

    # A payload accumulates historical transactions without their own
    # currency. Reject the batch rather than relabeling them after a change.
    def respect_verified_currency
      self.class.where(id: id).lock.pick(:id)
      linked_id = AccountProvider.where(provider_type: "SimplefinAccount", provider_id: id).pick(:account_id)
      return unless linked_id

      fixed_currency, verified = Account.where(id: linked_id).lock.pick(:currency, :verified_investment_snapshot_date)
      if verified && fixed_currency != currency
        errors.add(:currency, :verified_currency_mismatch, message: "must match the verified investment account")
      end
    end

    def parse_balance(balance_value)
      return nil if balance_value.nil?

      case balance_value
      when String
        BigDecimal(balance_value)
      when Numeric
        BigDecimal(balance_value.to_s)
      else
        nil
      end
    rescue ArgumentError
      nil
    end

    def parse_currency(currency_value)
      return "USD" if currency_value.blank?

      # SimpleFin currency can be a 3-letter code or a URL for custom currencies
      if currency_value.start_with?("http")
        # For custom currency URLs, we'll just use the last part as currency code
        # This is a simplification - in production you might want to fetch the currency info
        begin
          URI.parse(currency_value).path.split("/").last.upcase
        rescue URI::InvalidURIError => e
          Rails.logger.warn("Invalid currency URI for SimpleFin account: #{currency_value}, error: #{e.message}")
          "USD"
        end
      else
        currency_value.upcase
      end
    end

    def parse_balance_date(balance_date_value)
      parsed = Simplefin::DateUtils.parse_provider_time(balance_date_value)
      return parsed if parsed.present?
      return nil if balance_date_value.nil?

      Rails.logger.warn("Invalid balance date for SimpleFin account: #{balance_date_value}")
      nil
    rescue ArgumentError, TypeError, NameError
      Rails.logger.warn("Invalid balance date for SimpleFin account: #{balance_date_value}")
      nil
    end
    def has_balance
      return if current_balance.present? || available_balance.present?
      errors.add(:base, :no_balance)
    end
end
