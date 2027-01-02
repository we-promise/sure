# One X-ray rule. A subclass declares DEFAULTS, its thresholds in percent, and
# implements #evaluate.
#
# A verdict is :pass, :fail or :no_data. A rule whose input is absent or
# partial answers :no_data, never :pass.
class Portfolio::XRay::Rule
  # The settings a rule takes that name a record rather than a percentage. They
  # reach the rule in `thresholds`, unresolved: it looks them up in the
  # statement's family.
  ID_SETTINGS = [].freeze

  # `figure` is the measured share in percent, `threshold` the limit it was
  # held to (a [min, max] pair for a range rule such as AssetClassRange), and
  # `detail` the segment the verdict is about (an account name, a currency,
  # an asset class, a goal). `breached` is the side a failed share is on, :min
  # or :max, which `figure` cannot tell once rounded. A rule that measures no
  # share, such as EmergencyFund, leaves all but `detail` nil. `partial` is
  # true when `figure` leaves out holdings that could belong to the segment, so
  # the share could be higher.
  Result = Data.define(:key, :verdict, :figure, :threshold, :breached, :detail, :partial)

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
    def result(verdict, figure: nil, threshold: nil, breached: nil, detail: nil, partial: false)
      Result.new(key: self.class.key, verdict: verdict, figure: figure, threshold: threshold, breached: breached, detail: detail, partial: partial)
    end

    def no_data
      result(:no_data)
    end
end
