# The units a Zakat al-Fitr quantity can be in. Conversion between them is
# plain metric conversion; there is no sa' or mudd here.
module Fitr::Units
  GRAMS = { "kg" => 1000, "g" => 1 }.freeze
  ALL = GRAMS.keys.freeze

  def self.convert(quantity, from:, to:)
    quantity * GRAMS.fetch(from) / GRAMS.fetch(to)
  end
end
