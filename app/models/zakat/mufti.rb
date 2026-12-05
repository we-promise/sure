# A user who answers zakat questions sent through the app. Muftis see the
# question text only, never the asker's accounts or figures.
class Zakat::Mufti < ApplicationRecord
  belongs_to :user

  validates :user_id, uniqueness: true
end
