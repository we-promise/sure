# A zakat question a user sends to the app's muftis, and the answer.
class Zakat::Inquiry < ApplicationRecord
  belongs_to :user
  belongs_to :answered_by, class_name: "User", optional: true

  validates :question, presence: true, length: { minimum: 5, maximum: 2000 }
  validates :answer, length: { maximum: 5000 }

  scope :pending, -> { where(answered_at: nil) }
  scope :answered, -> { where.not(answered_at: nil) }

  def answered? = answered_at.present?

  def answer!(text, by:)
    update!(answer: text, answered_by: by, answered_at: Time.current)
  end

  def asker_display_name
    user.first_name.presence || I18n.t("zakat.inquiries.anonymous")
  end
end
