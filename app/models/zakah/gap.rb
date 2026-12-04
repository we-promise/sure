# One reason an estimate is incomplete. `reason` maps to zakah.gaps.<reason>;
# `subject` (an account, a metal) and `on` (a date) say what and when, if known.
Zakah::Gap = Data.define(:reason, :subject, :on) do
  def initialize(reason:, subject: nil, on: nil)
    super
  end
end

# Returned by every interface that isn't built yet.
Zakah::Gap::NOT_BUILT = Zakah::Gap.new(reason: :not_built)
