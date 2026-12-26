# The rules an asset class, sub-class, region and sector must meet, whoever
# answers them: the assistant's proposal or a person in the holding drawer.
module Security::ClassificationAnswer
  extend ActiveSupport::Concern

  included do
    # The same vocabularies `Security` validates, and for a concrete reason:
    # they are database check constraints on `securities`, so an answer outside
    # them would only fail later, at the write.
    validates :asset_class, inclusion: { in: Security::ASSET_CLASSES }, allow_nil: true
    validates :asset_sub_class, inclusion: { in: Security::ASSET_SUB_CLASSES }, allow_nil: true
    validates :region, inclusion: { in: Security::REGION_KEYS }, allow_nil: true
    # Free text, from a person, the model or an `/mcp` client. Bounded so one
    # entry cannot store megabytes in front of whoever reads it.
    validates :sector, length: { maximum: SECTOR_MAX_LENGTH }
    validate :sector_has_no_nul
  end

  SECTOR_MAX_LENGTH = 255

  private
    # Postgres refuses a NUL in a text column, so it is an invalid answer here
    # rather than an error at the write.
    def sector_has_no_nul
      errors.add(:sector, "must not contain a NUL character") if sector&.include?("\0")
    end
end
