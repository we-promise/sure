# A file the user keeps with an account: a contract, a loan offer, a deed, a
# policy. It is only stored, never parsed; bank statements belong to
# AccountStatement. It can also point at the bill it is the paperwork of.
#
# A filed document follows its account's sharing. Deleting the account keeps the
# file, which is then its owner's alone.
class AccountDocument < ApplicationRecord
  CATEGORIES = %w[contract insurance loan_offer deed invoice other].freeze
  MAX_PER_ACCOUNT = 50
  MAX_FILE_SIZE = 10.megabytes
  CONTENT_TYPES = %w[image/jpeg image/png image/gif image/webp application/pdf].freeze

  belongs_to :family
  belongs_to :account, optional: true
  belongs_to :owner, class_name: "User", optional: true
  belongs_to :recurring_transaction, optional: true
  has_one_attached :file

  before_validation :default_name

  scope :accessible_by, ->(user) {
    where(family_id: user.family_id, account_id: user.accessible_accounts.select(:id))
      .or(where(family_id: user.family_id, account_id: nil, owner_id: user.id))
  }
  scope :unused, -> { where(account_id: nil, recurring_transaction_id: nil) }

  validates :name, presence: true, length: { maximum: 200 }
  validates :category, inclusion: { in: CATEGORIES }
  validate :file_is_present_and_supported
  validate :recurring_transaction_belongs_to_family
  validate :account_has_room, if: :account_id_changed?
  validate :account_belongs_to_family

  # Documents follow their owner and accounts to another family. Bills stay
  # behind, so the links to them are dropped.
  def self.move_to_family(family, owner:, accounts:)
    where(account: accounts).or(where(account_id: nil, owner: owner))
      .update_all(family_id: family.id, recurring_transaction_id: nil, updated_at: Time.current)
  end

  # Locks the account so that concurrent uploads cannot both take the last slot,
  # and the document so that a family transfer cannot move it mid-save.
  def save_within_limit
    transaction do
      account&.lock!
      self.class.lock.find_by!(id: id, family_id: family_id) if persisted?
      save
    end
  end

  def readable_by?(user)
    return false unless family_id == user&.family_id

    account ? account.shared_with?(user) : owner_id == user.id
  end

  def annotatable_by?(user)
    account ? AccountPolicy.new(user, account).annotate? : readable_by?(user)
  end

  def deletable_by?(user)
    account ? AccountPolicy.new(user, account).update? : readable_by?(user)
  end

  private
    def default_name
      self.name = name.to_s.strip.presence || (file.filename.base if file.attached?)
    end

    def account_belongs_to_family
      errors.add(:account, :invalid) if account && account.family_id != family_id
    end

    def file_is_present_and_supported
      return errors.add(:file, :blank) unless file.attached?

      errors.add(:file, :too_large, max_mb: MAX_FILE_SIZE / 1.megabyte) if file.byte_size > MAX_FILE_SIZE
      errors.add(:file, :invalid_format) unless supported_format?
    end

    # A new upload is judged on the file's own signature: its name and declared
    # type are whatever the client says they are.
    def supported_format?
      upload = attachment_changes["file"]&.attachable
      return CONTENT_TYPES.include?(file.content_type) if upload.nil? || upload.is_a?(ActiveStorage::Blob)

      io = upload.respond_to?(:tempfile) ? upload.tempfile : upload[:io]
      io.rewind
      type = Marcel::MimeType.for(io)
      io.rewind
      CONTENT_TYPES.include?(type)
    end

    def recurring_transaction_belongs_to_family
      return if recurring_transaction.nil?

      errors.add(:recurring_transaction, :invalid) unless recurring_transaction.family_id == family_id
    end

    def account_has_room
      return if account.nil? || account.documents.where.not(id: id).count < MAX_PER_ACCOUNT

      errors.add(:base, :too_many, max: MAX_PER_ACCOUNT)
    end
end
