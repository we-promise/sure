# Net zakatable wealth on a date, line by line.
class Zakah::NetWealth
  Breakdown = Data.define(:lines, :zakatable_total, :eligible_debt, :surplus_assets,
                          :earned_interest, :interest_owed, :gaps)
  # ruling_key indexes the madhab's asset rulings (Zakah::Madhabs::Islamweb#assets).
  Line = Data.define(:account, :value, :ruling_key, :gaps)

  attr_reader :user

  def initialize(user)
    @user = user
  end

  def on(date)
    Breakdown.new(lines: [], zakatable_total: nil, eligible_debt: nil, surplus_assets: nil,
                  earned_interest: nil, interest_owed: nil, gaps: [ Zakah::Gap::NOT_BUILT ])
  end

  # One Breakdown per day, days with no data included, for walks over the hawl.
  def between(from, to)
    (from..to).index_with { |date| on(date) }
  end
end
