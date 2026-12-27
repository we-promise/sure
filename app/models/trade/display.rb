class Trade::Display
  attr_reader :entry

  def initialize(entry)
    @entry = entry
  end

  # Trade Activity label. For mutual-fund trades, replace only the ticker/symbol
  # with the security name; preserve the existing activity label and quantity.
  def display_name
    return entry.name unless show_security_name?
    return entry.name if entry.name.to_s.downcase.include?(security.name.downcase)

    ticker = security.ticker.to_s
    return entry.name if ticker.blank?

    # Replace the ticker wherever it appears as a standalone token (not only as
    # a trailing suffix), but skip the quantity in generated labels such as
    # "Buy 10 shares of 10" and avoid matching part of a larger number. A name
    # without the ticker is returned unchanged.
    symbol_pattern = /(?<!\w)(?<!\d\.)#{Regexp.escape(ticker)}(?!\w)(?!\.\d)(?!\s+(?:shares|units)\b)/
    entry.name.to_s.gsub(symbol_pattern) { security.name }
  end

  # Show security name (not ticker) when investment type is Mutual Fund.
  def show_security_name?
    security.present? && security.name.present? && (mutual_fund_account? || mutual_fund_security?)
  end

  def private_name?
    entry.source == BitcoinWalletAccount::Processor::SOURCE
  end

  def icon_text
    return security&.ticker.to_s.presence || entry.name.to_s unless show_security_name?

    security.name
  end

  private
    def trade
      entry.entryable
    end

    def security
      trade&.security
    end

    def account
      entry.account
    end

    def mutual_fund_account?
      account&.accountable_type == "Investment" && account&.accountable&.subtype == "mutual_fund"
    end

    def mutual_fund_security?
      # `asset_sub_class` is a validated enum; only "mutual_fund" qualifies.
      security&.asset_sub_class == "mutual_fund"
    end
end
