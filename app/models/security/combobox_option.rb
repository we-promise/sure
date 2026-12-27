class Security::ComboboxOption
  include ActiveModel::Model

  attr_accessor :symbol, :name, :logo_url, :exchange_operating_mic, :country_code, :price_provider, :currency, :isin

  def id
    "#{symbol}|#{exchange_operating_mic}|#{price_provider}"
  end

  def exchange_name
    Security.exchange_name_for(exchange_operating_mic)
  end

  def to_combobox_display
    exchange = exchange_name
    ticker = exchange.present? ? "#{symbol} (#{exchange})" : symbol

    [ ticker, name ].compact_blank.join(" - ")
  end
end
