# The Hijri calendars the hawl can count in. A madhab's hawl ruling names one
# (hawl[:calendar]); a new calendar is a Zakah::Calendars::Base subclass plus
# an entry here.
module Zakah::Calendar
  REGISTRY = { umm_al_qura: "Zakah::Calendars::UmmAlQura" }.freeze

  def self.keys = REGISTRY.keys
  def self.for(key) = REGISTRY.fetch(key).constantize.new
end
