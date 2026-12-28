class Security::ComboboxOption
  include ActiveModel::Model

  attr_accessor :symbol, :name, :logo_url, :exchange_operating_mic, :country_code, :price_provider, :currency, :isin

  # The value is resolved from Security#display_logo_url before this option is built.
  def display_logo_url
    logo_url
  end

  def id
    "#{symbol}|#{exchange_operating_mic}|#{price_provider}"
  end

  def exchange_name
    Security.exchange_name_for(exchange_operating_mic)
  end

  def ticker_label
    exchange = exchange_name
    exchange.present? ? "#{symbol} (#{exchange})" : symbol
  end

  def to_combobox_display
    [ ticker_label, name ].compact_blank.join(" - ")
  end
end
