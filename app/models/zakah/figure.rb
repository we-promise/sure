# An amount, or the reasons it can't be known. An unknown amount is nil, never
# zero, so a missing input can't read as "below nisab".
Zakah::Figure = Data.define(:amount, :gaps) do
  def self.known(money) = new(amount: money)
  def self.incomplete(gaps) = new(amount: nil, gaps: gaps)

  def initialize(amount:, gaps: [])
    gaps = Array(gaps).flatten.freeze
    raise ArgumentError, "amount must be nil exactly when there are gaps" if amount.nil? != gaps.any?

    super(amount:, gaps:)
  end

  def complete? = gaps.empty?
end
