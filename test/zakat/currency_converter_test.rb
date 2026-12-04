require 'minitest/autorun'
require_relative '../../app/models/zakat/currency_converter'
class ZakatCurrencyConverterTest < Minitest::Test
  def setup
    @date = Date.new(2026, 1, 1)
    @converter = Zakat::CurrencyConverter.new(rate_lookup: ->(f,t,d) { f == 'USD' && t == 'ILS' && d == @date ? '3.5' : nil })
  end
  def convert(amount='100', from='USD', to='ILS', date=@date)
    @converter.convert(amount: amount, from: from, to: to, date: date)
  end
  def test_conversion; assert_equal BigDecimal('350'), convert.amount; end
  def test_identity; assert_equal BigDecimal('100'), convert('100','EUR','EUR').amount; end
  def test_exact_date; assert_equal @date, convert.date; end
  def test_missing_history; assert_raises(Zakat::CurrencyConverter::MissingRate) { convert('100','USD','ILS',@date-1) }; end
  def test_precision; assert_equal BigDecimal('0.035'), convert('0.01').amount; end
  def test_negative; assert_equal BigDecimal('-350'), convert('-100').amount; end
  def test_float; assert_raises(ArgumentError) { convert(0.1) }; end
  def test_nan; assert_raises(ArgumentError) { convert('NaN') }; end
  def test_invalid_currency; assert_raises(ArgumentError) { convert('100','usd') }; end
  def test_invalid_date; assert_raises(ArgumentError) { convert('100','USD','ILS','2026-01-01') }; end
  def test_zero_rate
    c=Zakat::CurrencyConverter.new(rate_lookup: ->(*) { '0' })
    assert_raises(Zakat::CurrencyConverter::MissingRate) { c.convert(amount:'1',from:'USD',to:'EUR',date:@date) }
  end
end
