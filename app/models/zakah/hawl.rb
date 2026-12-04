# The lunar year the wealth has to stay above nisab for.
class Zakah::Hawl
  Status = Data.define(:found_start_on, :confirmed_start_on, :anniversary_on, :complete, :gaps)

  attr_reader :user

  def initialize(user)
    @user = user
  end

  def status(today)
    Status.new(found_start_on: nil, confirmed_start_on: nil, anniversary_on: nil, complete: false,
               gaps: [ Zakah::Gap::NOT_BUILT ])
  end
end
