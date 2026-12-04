# One per user: zakah is individual, even when accounts are shared.
class ZakahSetting < ApplicationRecord
  belongs_to :user

  validates :madhab, inclusion: { in: -> { Zakah::Madhab.keys } }

  def rules = Zakah::Madhab.for(madhab)
end
