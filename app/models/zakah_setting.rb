# One per user: zakah is individual, even when accounts are shared.
class ZakahSetting < ApplicationRecord
  belongs_to :user

  validates :madhab, inclusion: { in: -> { Zakah::Madhab.keys } }
  validate :hawl_start_on_is_valid

  def rules = Zakah::Madhab.for(madhab)

  # The user's own hawl start date, stamped as confirmed now; a blank date
  # clears both, so the page falls back to the date it finds.
  def confirm_hawl_start(date)
    self.hawl_start_on = date.presence
    self.hawl_confirmed_at = hawl_start_on && Time.current
    save
  end

  private
    # A failed cast is also nil, so check the input before treating it as a clear.
    def hawl_start_on_is_valid
      if hawl_start_on.nil? && hawl_start_on_before_type_cast.present?
        errors.add(:hawl_start_on, :invalid)
      elsif hawl_start_on && hawl_start_on > Date.current
        errors.add(:hawl_start_on, :in_future)
      end
    end
end
