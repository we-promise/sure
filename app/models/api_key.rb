class ApiKey < ApplicationRecord
  include Encryptable

  belongs_to :user

  # Encrypt display_key if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :display_key, deterministic: true
  end

  # Constants
  SOURCES = [ "web", "mobile", "monitoring" ].freeze
  DEMO_MONITORING_KEY = "demo_monitoring_key_a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6"
  EXPIRATION_PERIODS = { "30_days" => 30.days, "60_days" => 60.days, "90_days" => 90.days, "1_year" => 1.year }.freeze
  EXPIRATIONS = [ *EXPIRATION_PERIODS.keys, "custom", "none" ].freeze
  DEFAULT_EXPIRATION = "90_days"

  # Validations
  validates :display_key, presence: true, uniqueness: true
  validates :name, presence: true
  validates :scopes, presence: true
  validates :source, presence: true, inclusion: { in: SOURCES }
  validates :expiration, inclusion: { in: EXPIRATIONS }, allow_nil: true
  validate :scopes_supported
  validate :expires_in_future, on: :create
  validate :name_unique_among_active_keys, on: :create

  # Callbacks
  before_validation :set_display_key
  before_validation :set_expires_at, on: :create, if: :expiration
  before_destroy :prevent_demo_monitoring_key_destroy!

  # Scopes
  scope :active, -> { where(revoked_at: nil).where("expires_at IS NULL OR expires_at > ?", Time.current) }
  # SECURITY: excluding the demo monitoring key here is also the revocation guard
  # in Settings::ApiKeysController#destroy — a demo key id 404s in `set_api_key`
  # (it is not `.visible`) before it can be revoked. Do NOT broaden this scope to
  # include monitoring keys without adding another explicit destroy guard.
  scope :visible, -> { where.not(display_key: DEMO_MONITORING_KEY) }

  # Class methods
  def self.find_by_value(plain_key)
    return nil unless plain_key

    # Find by encrypted display_key (deterministic encryption allows querying)
    api_key = find_by(display_key: plain_key)
    api_key if api_key&.active?
  end

  def self.generate_secure_key
    SecureRandom.hex(32)
  end

  # Instance methods
  def active?
    !revoked? && !expired?
  end

  def revoked?
    revoked_at.present?
  end

  def expired?
    expires_at.present? && expires_at <= Time.current
  end

  def key_matches?(plain_key)
    display_key == plain_key
  end

  def revoke!
    raise ActiveRecord::RecordNotDestroyed, "Cannot revoke demo monitoring API key" if demo_monitoring_key?
    update!(revoked_at: Time.current)
  end

  def delete
    raise ActiveRecord::RecordNotDestroyed, "Cannot destroy demo monitoring API key" if demo_monitoring_key?
    super
  end

  def demo_monitoring_key?
    display_key == DEMO_MONITORING_KEY
  end

  def update_last_used!
    update_column(:last_used_at, Time.current)
  end

  # Get the plain text API key for display (automatically decrypted by Rails)
  def plain_key
    display_key
  end

  # Temporarily store the plain key for creation flow
  attr_accessor :key

  # The form's choice, one of EXPIRATIONS, and the date that goes with "custom".
  # Left nil, expires_at is stored as given.
  attr_accessor :expiration, :expires_on

  def access
    ApiKey::Scopes.new(scopes)
  end

  private

    def set_display_key
      if key.present?
        self.display_key = key
      end
    end

    # A key lasts through the end of its last day in the family's time zone.
    def set_expires_at
      self.expires_at = case expiration
      when *EXPIRATION_PERIODS.keys then EXPIRATION_PERIODS[expiration].from_now.end_of_day
      when "custom" then parsed_expires_on&.in_time_zone&.end_of_day
      end
    end

    def parsed_expires_on
      Date.iso8601(expires_on.to_s) if expires_on.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
    rescue Date::Error
      nil
    end

    def scopes_supported
      return if scopes.blank?

      errors.add(:scopes, :unsupported) unless access.valid?
    end

    def expires_in_future
      if expiration == "custom" && expires_at.nil?
        errors.add(:expires_on, expires_on.blank? ? :blank : :invalid)
      elsif expired?
        errors.add(expiration ? :expires_on : :expires_at, :not_in_future)
      end
    end

    def name_unique_among_active_keys
      return if name.blank? || user.blank?
      scope = user.api_keys.active.visible.where(name: name)
      scope = scope.where.not(id: id) if persisted?
      errors.add(:name, :taken) if scope.exists?
    end

    def prevent_demo_monitoring_key_destroy!
      return unless demo_monitoring_key?

      errors.add(:base, :cannot_destroy_demo_key)
      throw(:abort)
    end
end
