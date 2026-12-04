# The nisab threshold (R1a) for one metal at one price per gram.
class Zakat::Nisab
  class MissingPriceError < StandardError
    def initialize(metal)
      super("No #{metal} price per gram is available to work out the nisab")
    end
  end

  attr_reader :metal, :price_per_gram

  def initialize(metal:, price_per_gram:)
    @metal = metal.to_sym
    Zakat::Rules.nisab_grams(@metal)

    raise MissingPriceError.new(@metal) unless price_per_gram.is_a?(Money) && price_per_gram.positive?

    @price_per_gram = price_per_gram
  end

  def grams
    Zakat::Rules.nisab_grams(metal)
  end

  def amount
    price_per_gram * grams
  end

  def currency
    price_per_gram.currency
  end

  def exchange_to(other_currency, date:)
    self.class.new(metal: metal, price_per_gram: price_per_gram.exchange_to(other_currency, date: date))
  end

  def ==(other)
    other.is_a?(self.class) && metal == other.metal && price_per_gram == other.price_per_gram
  end
  alias_method :eql?, :==

  def hash
    [ self.class, metal, price_per_gram.amount, price_per_gram.currency.iso_code ].hash
  end
end
