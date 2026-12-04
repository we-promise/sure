# The nisab threshold on a date.
class Zakah::Nisab
  # threshold, gold and silver are Money or nil; basis is the basis applied
  # (:gold or :silver); *_quote_on is the date of the XAU/XAG quote.
  Value = Data.define(:threshold, :basis, :gold, :silver, :gold_quote_on, :silver_quote_on, :gaps)

  attr_reader :user

  def initialize(user)
    @user = user
  end

  def on(date)
    Value.new(threshold: nil, basis: nil, gold: nil, silver: nil, gold_quote_on: nil, silver_quote_on: nil,
              gaps: [ Zakah::Gap::NOT_BUILT ])
  end

  def between(from, to)
    (from..to).index_with { |date| on(date) }
  end
end
