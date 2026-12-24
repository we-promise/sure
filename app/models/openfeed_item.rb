# frozen_string_literal: true

class OpenfeedItem < ProviderItem
  include Encryptable, DestroyableLater

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :app_private_key
    encrypts :dpop_private_key
    encrypts :refresh_token
    encrypts :access_token
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  validates :name, presence: true

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :openfeed_accounts, dependent: :destroy
  has_many :accounts, through: :openfeed_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active.with_credentials }
  scope :ordered, -> { order(created_at: :desc) }
  scope :with_credentials, -> { where.not(refresh_token: nil).where.not(grant_id: nil) }
end
