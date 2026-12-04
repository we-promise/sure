# A user's zakat choices: madhab, rule overrides and numeric parameters.
# Zakat is an individual obligation, so this belongs to the user, not the family.
class ZakatProfile < ApplicationRecord
  belongs_to :user
  belongs_to :payment_category, class_name: "Category", optional: true
  belongs_to :payment_tag, class_name: "Tag", optional: true

  MADHAB_SOURCES = %w[explicit existing_user_default skipped_default].freeze

  validates :madhab, inclusion: { in: Zakat::Profile::MADHABS }
  validates :madhab_source, inclusion: { in: MADHAB_SOURCES }
  validates :user_id, uniqueness: true
  validate :payment_markers_belong_to_family
  validate :overrides_are_known

  before_validation :normalize_overrides

  def to_profile
    Zakat::Profile.new(madhab: madhab, overrides: overrides, param_overrides: param_overrides)
  end

  def onboarded?
    onboarded_at.present?
  end

  # True only when the user picked the madhab; a default given to an existing
  # user, or the fallback after skipping setup, is not a choice.
  def explicit_choice?
    madhab_source == "explicit"
  end

  # The user's saved profile, or nil when they have none yet (a user created
  # after the feature launched who has not finished setup).
  def self.for_user(user)
    find_by(user: user)
  end

  # The optional choice made during sign-up. A blank or unknown value saves
  # nothing (the first Zakat visit asks instead). A real choice is explicit and
  # replaces only a default, never an earlier explicit choice made elsewhere.
  def self.record_signup_choice!(user, madhab)
    madhab = madhab.to_s
    return unless Zakat::Profile::MADHABS.include?(madhab)

    profile = find_or_initialize_by(user: user)
    profile.update!(madhab: madhab, madhab_source: "explicit", onboarded_at: profile.onboarded_at || Time.current)
  rescue ActiveRecord::RecordNotUnique
    retry
  end

  # Gives every user without a profile the Contemporary default, marked as not
  # chosen. Never overwrites an existing profile (an explicit choice stays) and
  # is safe to run again. The launch migration runs the same statement.
  def self.backfill_existing_users!
    connection.exec_update(<<~SQL)
      INSERT INTO zakat_profiles (user_id, madhab, madhab_source, overrides, param_overrides, created_at, updated_at)
      SELECT users.id, 'contemporary', 'existing_user_default', '{}'::jsonb, '{}'::jsonb, NOW(), NOW()
      FROM users
      ON CONFLICT (user_id) DO NOTHING
    SQL
  end

  private
    def normalize_overrides
      self.overrides = (overrides || {}).to_h.transform_keys(&:to_s).compact_blank
      self.param_overrides = (param_overrides || {}).to_h.transform_keys(&:to_s).compact_blank
    end

    def overrides_are_known
      rulebook = Zakat::Rulebook.instance
      overrides.each do |topic, option|
        unless rulebook.topic_keys.include?(topic) && rulebook.options_for(topic).include?(option.to_s)
          errors.add(:overrides, :invalid)
        end
      end
      unknown_params = param_overrides.keys - Zakat::Profile::NUMERIC_PARAMS
      errors.add(:param_overrides, :invalid) if unknown_params.any?
    end

    def payment_markers_belong_to_family
      if payment_category && payment_category.family_id != user&.family_id
        errors.add(:payment_category, :invalid)
      end
      if payment_tag && payment_tag.family_id != user&.family_id
        errors.add(:payment_tag, :invalid)
      end
    end
end
