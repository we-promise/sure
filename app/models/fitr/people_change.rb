# Changing who is in an existing season: what would change, and the change
# itself in one transaction. People who stay keep their copied name and
# relationship; only the user's active people can be added.
class Fitr::PeopleChange
  include ActiveModel::Validations

  attr_reader :season, :kept, :added

  validate :people_available
  validate :something_changed, on: :apply, if: -> { errors.none? }

  # keep_ids are the season's own season-people ids; add_ids are ids of the
  # user's people who aren't in the season yet.
  def initialize(season, keep_ids:, add_ids:)
    @season = season
    @keep_ids = Array(keep_ids).compact_blank.uniq
    @add_ids = Array(add_ids).compact_blank.uniq
    @kept = season_people.select { |season_person| @keep_ids.include?(season_person.id) }
    joined = season_people.filter_map(&:fitr_person_id)
    @added = season.user.fitr_people.active.where(id: @add_ids).where.not(id: joined).order(:name).to_a
  end

  def removed = season_people - kept

  def changed? = added.any? || removed.any?

  # The required amount now and after the change; nil while no rate is applied.
  def required_before = required_for(season_people.size)
  def required_after = required_for(kept.size + added.size)

  def apply
    return false unless valid?(:apply)

    FitrSeason.transaction do
      removed.each(&:destroy!)
      added.each { |person| season.add_person(person) }
      season.people_changed_at = Time.current
      season.save!
    end
    true
  end

  private
    def season_people
      @season_people ||= season.season_people.sort_by { |season_person| [ season_person.name.downcase, season_person.id ] }
    end

    def required_for(count)
      Fitr::Calculator.required_for(season.per_person, count) if season.rate_applied?
    end

    def people_available
      errors.add(:base, :unavailable_people) if kept.size != @keep_ids.size || added.size != @add_ids.size
    end

    def something_changed
      errors.add(:base, :unchanged) unless changed?
    end
end
