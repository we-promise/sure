# One per user: zakah is individual, even when accounts are shared.
class ZakahSetting < ApplicationRecord
  belongs_to :user

  validates :madhab, inclusion: { in: -> { Zakah::Madhab.keys } }
  validate :hawl_start_on_not_in_future

  def rules = Zakah::Madhab.for(madhab)

  # The user's own hawl start date, stamped as confirmed now; a blank date
  # clears both, so the page falls back to the date it finds.
  def confirm_hawl_start(date)
    self.hawl_start_on = date.presence
    self.hawl_confirmed_at = hawl_start_on && Time.current
    save
  end

  private
    # A hawl can't start on a day that hasn't come yet. Date.current is in the
    # family's time zone during a request.
    def hawl_start_on_not_in_future
      errors.add(:hawl_start_on, :in_future) if hawl_start_on && hawl_start_on > Date.current
    end
end
