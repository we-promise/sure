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
    # Some providers give no exchange, which would leave empty brackets.
    return [ symbol, name ].compact_blank.join(" - ") if exchange_name.blank?

    I18n.t(
      "securities.combobox.display",
      symbol: symbol,
      name: name,
      exchange: exchange_name
    )
  end
end
