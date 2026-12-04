# The nisab threshold (R1a) for one metal at one price per gram.
class Zakat::Nisab
  class PriceError < StandardError; end

  class MissingPriceError < PriceError
    def initialize(metal)
      super("No #{metal} price per gram is available to work out the nisab")
    end
  end

  class InvalidPriceError < PriceError
    def initialize(metal, price)
      super("The #{metal} price per gram must be above zero to work out the nisab, got #{price.inspect}")
    end
  end

  attr_reader :metal, :price_per_gram

  # :ok, :missing (nil) or :invalid (not Money, zero or negative). Callers that
  # read prices from user records check this first, so a bad price is reported
  # instead of raising.
  def self.price_status(price_per_gram)
    if price_per_gram.nil?
      :missing
    elsif price_per_gram.is_a?(Money) && price_per_gram.positive?
      :ok
    else
      :invalid
    end
  end

  def initialize(metal:, price_per_gram:)
    @metal = Zakat::Rules.validate_option!(:nisab_metal, metal)

    case self.class.price_status(price_per_gram)
    when :missing then raise MissingPriceError.new(@metal)
    when :invalid then raise InvalidPriceError.new(@metal, price_per_gram)
    end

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
