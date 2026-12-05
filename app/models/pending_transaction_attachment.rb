class PendingTransactionAttachment < ApplicationRecord
  belongs_to :user
  belongs_to :family
  has_one_attached :file, dependent: :purge_later

  before_validation :set_upload_id, on: :create
  validates :upload_id, :filename, :expires_at, presence: true

  def expired? = expires_at <= Time.current

  private
    def set_upload_id
      self.upload_id ||= SecureRandom.urlsafe_base64(32)
    end
end
