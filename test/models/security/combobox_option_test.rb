require "test_helper"

class Security::ComboboxOptionTest < ActiveSupport::TestCase
  test "the display puts the exchange right after the ticker" do
    option = Security::ComboboxOption.new(symbol: "VUSA", name: "Vanguard S&P 500", exchange_operating_mic: "XAMS")

    assert_equal "VUSA (Euronext Amsterdam) - Vanguard S&P 500", option.to_combobox_display
  end

  # Some providers give no exchange for a US ticker.
  test "the display has no empty brackets without an exchange" do
    option = Security::ComboboxOption.new(symbol: "AAPL", name: "Apple Inc")

    assert_equal "AAPL - Apple Inc", option.to_combobox_display
  end
end
