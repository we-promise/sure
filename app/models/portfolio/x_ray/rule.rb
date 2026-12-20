# One X-ray rule. A subclass declares DEFAULTS, its thresholds in percent, and
# implements #evaluate.
#
# A verdict is :pass, :fail or :no_data. A rule whose input is absent or
# partial answers :no_data, never :pass.
class Portfolio::XRay::Rule
  # `figure` is the measured share in percent, `threshold` the limit it was
  # held to (a [min, max] pair for a range rule such as AssetClassRange), and
  # `detail` the segment the verdict is about (an account name, a currency,
  # an asset class).
  Result = Data.define(:key, :verdict, :figure, :threshold, :detail)

  def self.key
    name.demodulize.underscore
  end

  attr_reader :statement, :thresholds

  def initialize(statement, thresholds)
    @statement = statement
    @thresholds = thresholds
  end

  def evaluate
    raise NotImplementedError
  end

  private
    def result(verdict, figure: nil, threshold: nil, detail: nil)
      Result.new(key: self.class.key, verdict: verdict, figure: figure, threshold: threshold, detail: detail)
    end

    def no_data
      result(:no_data)
    end
end
