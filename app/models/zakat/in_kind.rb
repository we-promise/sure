# Zakat on wealth that is not held in accounts: harvests (crops, dates,
# raisins, olives) and grazing livestock. These are paid from the produce or
# the herd itself, so they are reported apart from the cash total.
class Zakat::InKind
  def initialize(user:, profile:, as_of: Date.current)
    @user = user
    @profile = profile
    @as_of = as_of
  end

  def harvests
    @harvests ||= Zakat::Crops.new(profile: @profile).assess_all(
      ZakatHarvest.where(user: @user).where(harvested_on: ..@as_of).order(harvested_on: :desc).to_a
    )
  end

  def herds
    @herds ||= ZakatLivestockHerd.where(user: @user).order(:species, :id).map do |herd|
      Zakat::Livestock.new(profile: @profile, as_of: @as_of).assess(herd)
    end
  end

  def any?
    harvests.any? || herds.any?
  end

  def as_json(*)
    { harvests: harvests.map(&:as_json), herds: herds.map(&:as_json) }
  end
end
